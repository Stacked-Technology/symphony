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
