import unittest

from decision_delivery import deliver, digest, workflow_owner


class DeliveryTest(unittest.TestCase):
    def setUp(self):
        self.target = dict(id="queue", owner="recipient", reference="pinned")
        self.task = dict(self.target, version=7, lifecycle="open", checkpoint="Keep prior work.\n")
        self.records = {}
        self.attempts = []

    def fetch(self):
        return self.task.copy()

    def append(self, old, new):
        self.assertEqual(old, self.task)
        self.assertTrue(any(entry["state"] == "reserved" for entry in self.records.values()))
        self.attempts.append((old["version"], new))
        self.task.update(version=old["version"] + 1, checkpoint=new)

    def args(self, **changes):
        base = dict(target=self.target, candidate=dict(number=42, head="a" * 40), question="Allow validation?",
                    current=lambda: True, fetch=self.fetch, append=self.append, load=self.records.get,
                    save=self.records.__setitem__, now=100)
        return {**base, **changes}

    def send(self, **changes):
        return deliver(decision=digest("approval"), **self.args(**changes))

    def test_preserves_prior_content_and_recovers_a_lost_reply(self):
        def lost(old, new):
            self.append(old, new)
            raise TimeoutError()

        self.assertEqual(self.send(append=lost), "confirmed")
        self.assertEqual(self.task["checkpoint"], "Keep prior work.\n\nAllow validation?")
        self.assertEqual(self.send(now=300), "confirmed")
        self.assertEqual(len(self.attempts), 1)
        self.assertNotIn("prior work", str(self.records))
        self.records.clear()
        self.assertEqual(self.send(), "covered")
        self.assertEqual(len(self.attempts), 1)

    def test_candidate_identity_and_independent_coverage(self):
        self.assertEqual(self.send(covered=lambda old: "prior work" in old), "covered")
        self.assertEqual(self.send(candidate=dict(number=42, head="b"*40), question="Allow revision 2?"), "confirmed")
        self.assertEqual(len(self.records), 2)
        self.assertEqual(len(self.attempts), 1)

    def test_wrong_task_stale_decision_and_limit(self):
        for change in (dict(id="other"), dict(owner="other"), dict(reference="changed"), dict(finished="yes"),
                       dict(version=True), dict(lifecycle="closed"), dict(checkpoint=None)):
            self.records.clear()
            self.assertEqual(self.send(fetch=lambda: dict(self.task, **change)), "unavailable")
        self.records.clear()
        self.assertEqual(self.send(current=lambda: False), "stale")
        self.assertEqual(self.send(limit=10), "full")
        self.assertFalse(self.attempts)

    def test_concurrent_edit_is_never_overwritten(self):
        def competing(old, new):
            self.task.update(version=8, checkpoint="Another edit")
            raise ValueError()

        self.assertEqual(self.send(append=competing), "conflict")
        self.assertEqual(self.send(now=200), "conflict")
        self.assertEqual(self.task["checkpoint"], "Another edit")

    def test_ambiguous_write_replays_only_identical_cas_with_bounded_delays(self):
        def unknown(old, new):
            self.attempts.append((old["version"], new))
            raise TimeoutError()

        for now, state in [(100, "retry"), (159, "backoff"), (160, "retry"), (459, "backoff"),
                           (460, "exhausted"), (999, "exhausted")]:
            self.assertEqual(self.send(now=now, append=unknown), state)
        self.assertEqual(len(self.attempts), 3)
        self.assertEqual(len(set(self.attempts)), 1)

    def test_reconcile_after_restart_requires_exact_line_and_version(self):
        def crash(old, new):
            self.append(old, new)
            raise SystemExit()

        with self.assertRaises(SystemExit):
            self.send(append=crash)
        self.assertEqual(self.send(now=160), "confirmed")
        self.assertEqual(len(self.attempts), 1)
        self.records.clear()
        self.task.update(checkpoint="Other edit", version=9)
        with self.assertRaises(SystemExit):
            self.send(append=crash)
        self.task.update(checkpoint="Removed after crash", version=11)
        self.assertEqual(self.send(now=160), "conflict")
        self.assertEqual(len(self.attempts), 2)

    def test_workflow_request_requires_exact_attempt_and_a_fresh_verifier(self):
        candidate = dict(number=29, head="a"*40, base="b"*40, target="stage", repository="org/project",
                         run_id=12, attempt=1, job_id=910, workflow="validation")
        options = self.args(candidate=candidate)
        del options["current"]
        self.assertEqual(workflow_owner(verify=lambda _: False, **options), "stale")
        self.assertEqual(workflow_owner(verify=lambda c: c == candidate, **options), "confirmed")
        with self.assertRaises(ValueError):
            workflow_owner(verify=lambda _: True, **dict(options, candidate=dict(candidate, job_id=False)))
        self.assertEqual(len(self.attempts), 1)

    def test_truncated_reservation_does_not_restart_the_counter(self):
        self.assertEqual(self.send(append=lambda *_: None), "retry")
        record, = self.records.values()
        record.pop("version")
        self.assertEqual(self.send(now=200), "invalid")
        self.assertFalse(self.attempts)

    def test_checkpoint_limit_is_a_durable_hold(self):
        for timestamp in (100, 160, 460, 3600):
            self.assertEqual(self.send(now=timestamp, limit=20), "full")
        self.assertEqual(self.task["checkpoint"], "Keep prior work.\n")
        self.assertFalse(self.attempts)

    def park(self):
        self.task["checkpoint"] = "x" * 1981 + "🔒"
        reads = []

        def read():
            reads.append(self.task["version"])
            return self.fetch()

        def unexpected():
            reads.append("unexpected observer call")

        for now, state in [(100, "full"), (159, "backoff"), (160, "full"),
                           (459, "backoff"), (460, "full")]:
            self.assertEqual(self.send(now=now, fetch=read, owner_observation=unexpected), state)
        self.assertEqual(reads, [7, 7, 7])
        self.assertFalse(self.attempts)
        record, = self.records.values()
        self.assertNotIn("version", record)
        self.assertNotIn("payload", record)
        return record

    def test_only_a_newer_authenticated_checkpoint_can_restore_room(self):
        record = self.park()
        self.assertEqual(record["full_version"], 7)
        calls = []

        def failed():
            raise TimeoutError()

        for observation in (None, failed, lambda: None, dict(self.task, owner="other", version=9, checkpoint=""),
                            dict(self.task, lifecycle="closed", version=9, checkpoint=""),
                            dict(self.task, version=6, checkpoint=""), dict(self.task, checkpoint="")):
            self.assertEqual(self.send(now=600, owner_observation=observation, fetch=lambda: calls.append("read"),
                                       current=lambda: calls.append("verify")), "full")
        self.assertEqual(next(iter(self.records.values())), record)
        self.task.update(version=8, checkpoint="z" * 2000)  # An edit without space.
        self.assertEqual(self.send(now=700, owner_observation=self.fetch), "full")
        self.assertEqual(next(iter(self.records.values()))["full_version"], 8)
        self.task.update(checkpoint="Another owner's note.")
        self.assertEqual(self.send(now=800, owner_observation=self.fetch), "full")
        self.assertFalse(self.attempts)
        self.assertFalse(calls)
        self.task.update(version=9)
        self.assertEqual(self.send(now=900, owner_observation=self.fetch(),
                                   fetch=lambda: calls.append("read") or self.fetch(),
                                   current=lambda: calls.append("verify") or True), "confirmed")
        self.assertEqual(calls, ["verify", "read"])
        self.assertEqual(self.attempts, [(9, "Another owner's note.\nAllow validation?")])
        self.assertNotIn("owner's note", str(self.records))

    def test_recovered_delivery_rechecks_permission_and_bounds_the_original_cas(self):
        self.park()
        self.task.update(version=8, checkpoint="Saved elsewhere.")
        self.assertEqual(self.send(now=500, owner_observation=self.fetch, current=lambda: False), "stale")
        self.assertFalse(self.attempts)
        self.task.update(version=9)
        probes = []

        def observe():
            probes.append(self.task["version"])
            return self.fetch()

        def unknown(old, text):
            self.attempts.append((old["version"], text))
            raise TimeoutError()

        for now, result in [(600, "retry"), (659, "backoff"), (660, "retry"), (959, "backoff"),
                            (960, "exhausted"), (2000, "exhausted")]:
            self.assertEqual(self.send(now=now, owner_observation=observe, append=unknown), result)
        self.assertEqual(self.attempts, [(9, "Saved elsewhere.\nAllow validation?")] * 3)
        self.assertEqual(probes, [9])

    def test_recovery_after_a_crash_will_not_restore_a_removed_line(self):
        self.park()
        self.task.update(version=8, checkpoint="New note")

        def crash(old, text):
            self.append(old, text)
            raise SystemExit()

        with self.assertRaises(SystemExit):
            self.send(now=600, owner_observation=self.fetch, append=crash)
        self.task.update(version=10, checkpoint="Owner edited again")
        for now in (660, 800):
            self.assertEqual(self.send(now=now, owner_observation=self.fetch), "conflict")
        self.assertEqual(len(self.attempts), 1)
        self.assertEqual(self.task["checkpoint"], "Owner edited again")

    def test_legacy_full_needs_a_baseline_but_an_existing_line_is_covered(self):
        entry = self.park()
        del entry["full_version"]
        self.task.update(version=12, checkpoint="New note")
        self.assertEqual(self.send(now=600, owner_observation=self.fetch), "full")
        self.assertEqual(self.send(now=800, owner_observation=self.fetch), "full")
        self.assertEqual(next(iter(self.records.values()))["full_version"], 12)
        self.task.update(version=13, checkpoint="New note\nAllow validation?")
        self.assertEqual(self.send(now=1000, owner_observation=self.fetch), "covered")
        self.assertFalse(self.attempts)

    def test_parked_reservation_cannot_be_rearmed_by_owner_observations(self):
        calls = []
        self.assertEqual(self.send(append=lambda *_: None), "retry")
        for now in (160, 460):
            self.assertEqual(self.send(now=now, limit=20), "full")
        self.task.update(version=8, checkpoint="")
        self.assertEqual(self.send(now=600, owner_observation=lambda: calls.append(1) or self.fetch()), "full")
        self.assertFalse(calls)
        self.assertFalse(self.attempts)

    def test_mixed_or_invalid_journal_cannot_restore_the_budget(self):
        entry = self.park()
        probes = []
        for fields in (dict(full_version=True), dict(full_version=0), dict(payload="a" * 64),
                       dict(version=8, payload="a" * 64)):
            self.records[entry["key"]] = dict(entry, **fields)
            self.assertEqual(self.send(now=500, owner_observation=lambda: probes.append(1)), "invalid")
        self.assertFalse(probes or self.attempts)

    def test_owner_edit_between_observation_and_reservation_uses_original_version(self):
        self.park()
        self.task.update(version=8, checkpoint="Retained")
        seen = []

        def verify():
            self.task.update(version=9, checkpoint="Later")
            return True

        def cas(old, text):
            seen.append((old["version"], old["checkpoint"], text))
            raise ValueError("task changed")

        self.assertEqual(self.send(now=600, owner_observation=self.task, current=verify, append=cas), "conflict")
        self.assertEqual(seen, [(8, "Retained", "Retained\nAllow validation?")])
        self.assertEqual(self.task["checkpoint"], "Later")

    def test_verifier_outage_never_rearms_the_ordinary_read_budget(self):
        self.park()
        self.task.update(version=8, checkpoint="Room")
        reads = []

        def unavailable():
            raise TimeoutError()

        def read():
            reads.append(self.task["version"])
            return self.fetch()

        self.assertEqual(self.send(now=500, owner_observation=self.fetch, current=unavailable), "unavailable")
        self.task.update(version=7)  # Stale readback cannot authorize an append.
        self.assertEqual(self.send(now=560, fetch=read), "full")
        self.task.update(version=8)
        self.assertEqual(self.send(now=860, fetch=read, current=unavailable), "exhausted")
        self.assertEqual(self.send(now=2000, owner_observation=read, fetch=read), "exhausted")
        self.assertEqual(reads, [7, 8])
        self.assertFalse(self.attempts)

    def test_existing_line_is_covered_without_requiring_space_or_legacy_baseline(self):
        entry = self.park()
        del entry["full_version"]
        self.task.update(version=10, checkpoint="Allow validation?\n" + "x" * 1982)
        self.assertEqual(self.send(now=500, owner_observation=self.fetch), "covered")
        self.assertFalse(self.attempts)

    def test_exact_limit_and_final_crash_still_allow_one_readback(self):
        self.park()
        self.task.update(version=8, checkpoint="x" * 1980 + "🔒")

        def crash(old, text):
            self.append(old, text)
            raise SystemExit()

        for now in (500, 560):
            self.assertEqual(self.send(now=now, owner_observation=self.fetch, append=lambda *_: None), "retry")
        with self.assertRaises(SystemExit):
            self.send(now=860, append=crash)
        self.assertEqual(self.send(now=861), "confirmed")
        self.assertEqual(len(self.task["checkpoint"].encode("utf-16-le")) // 2, 2000)
        self.assertEqual(len(self.attempts), 1)
