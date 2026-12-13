"""Exercise the real coordinator tick with trusted, deterministic callbacks."""

import json
from pathlib import Path
import runpy
import tempfile
import unittest

from release_schedule import in_window, tick


class Schedule(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.store = Path(temp.name) / "releases"
        self.cfg = dict(enabled=True, repository="org/project", source="next", target="stable",
                        interval_seconds=900)
        self.snap = dict(integration="1" * 40, main="2" * 40, tree="3" * 40,
                         count=2, contains_main=True, reviewed=True, held=False)
        self.seen = dict(state="pending", pr=27)
        self.reply = dict(pr=27, action="waiting for checks")
        self.now = 180000
        self.calls, self.handoffs = [], []

    def capture(self):
        self.calls.append("capture")
        return self.snap.copy()

    def advance(self, snap, action):
        self.calls.append((action, snap["idempotency_key"]))
        return self.reply.copy()

    def observe(self, snap, pr):
        self.calls.append(("observe", pr))
        return self.seen.copy()

    def investigate(self, payload):
        self.handoffs.append(payload)
        return "triage-record"

    def tick(self, after=0, entry=tick, **kwargs):
        callbacks = dict(capture=self.capture, advance=self.advance, observe=self.observe,
                         handoff=self.investigate, decision=lambda s, r, p: "decision-" + r)
        return entry(self.cfg, self.store, now=self.now + after, **{**callbacks, **kwargs})

    def restart(self, after):
        module = runpy.run_path(str(Path(__file__).with_name("release_schedule.py")))
        return self.tick(after, module["tick"])

    def merged(self):
        self.seen.update(state="merged", merge="4" * 40, parents=[self.snap["main"], self.snap["integration"]],
                         tree=self.snap["tree"])

    def test_opt_in_window_and_no_work(self):
        for enabled in (None, False, "true", 1):
            self.cfg["enabled"] = enabled
            self.assertEqual(self.tick(), {"action": "disabled"})
        self.assertFalse(self.store.exists())
        self.cfg.update(enabled=True, window={"start": "22:00", "end": "02:00"})
        self.assertTrue(in_window(self.cfg, 22 * 3600))
        self.assertTrue(in_window(self.cfg, 86400))
        self.assertFalse(in_window(self.cfg, 2 * 3600))
        self.assertFalse(in_window(dict(self.cfg, window={"start": "24:00"}), 86400))
        self.assertEqual(self.tick()["action"], "outside window")
        self.assertFalse(self.calls)
        self.cfg.pop("window")
        self.snap["count"] = 0
        self.assertEqual(self.tick()["action"], "no changes")
        self.snap["count"] = 1
        self.assertEqual(self.restart(899)["action"], "not due")
        self.snap["already_released"] = True
        self.assertEqual(self.tick(900)["action"], "already released")
        self.assertEqual(self.calls, ["capture", "capture"])

    def test_single_lease_and_durable_publication_intent(self):
        def partial(snap, action):
            self.assertEqual(self.tick()["action"], "occupied")
            self.assertEqual(action, "publish")
            self.key = snap["idempotency_key"]
            return {"action": "branch reserved"}

        self.assertEqual(self.tick(advance=partial)["action"], "branch reserved")
        self.assertEqual(self.restart(0)["action"], "duplicate")
        self.assertEqual(self.restart(60)["pr"], 27)
        self.assertEqual(self.calls[-1], ("reconcile", self.key))
        self.assertEqual(self.restart(120)["pr"], 27)
        self.assertEqual(self.calls[-3:], [("observe", 27), "capture", ("admit", self.key)])
        self.snap["admitted"] = True
        self.tick(180)
        self.assertEqual(self.calls[-1], ("wait", self.key))
        self.snap.update(checks=True, protection=True, review_current=True, tested_tree=True)
        self.tick(240)
        self.assertEqual(self.calls[-1], ("merge", self.key))
        self.snap["review_current"] = False
        self.tick(300)
        self.assertEqual(self.calls[-1], ("wait", self.key))

    def test_separate_merge_delivery_deduplication_and_new_work(self):
        self.tick()
        self.merged()
        self.seen["decision"] = "missing-receipt"
        self.assertEqual(self.restart(30)["decision"], "missing-receipt")
        self.assertEqual(self.tick(60)["action"], "merged")
        self.seen.update(state="delivered", delivery={"merge": "5" * 40, "verified": True})
        self.assertEqual(self.tick(90)["action"], "verification mismatch")
        self.seen["delivery"]["merge"] = self.seen["merge"]
        self.assertEqual(self.restart(120)["action"], "delivered")
        self.assertEqual(self.restart(900)["action"], "already released")
        self.snap.update(integration="6" * 40, main=self.seen["merge"], tree="7" * 40)
        self.assertEqual(self.tick(1799)["action"], "not due")
        self.reply["pr"] = 28
        self.assertEqual(self.tick(1800)["pr"], 28)
        published = [k for a, k in (c for c in self.calls if isinstance(c, tuple)) if a == "publish"]
        self.assertEqual(len(set(published)), 2)

    def test_outside_window_only_observes_and_no_deployment_is_explicit(self):
        self.tick()
        self.cfg["window"] = {"start": "06:00", "end": "07:00"}
        self.calls.clear()
        self.assertEqual(self.tick(1)["action"], "outside window")
        self.assertEqual(self.calls, [("observe", 27)])
        self.merged()
        self.seen["parents"].reverse()
        self.assertEqual(self.tick(2)["action"], "verification mismatch")
        self.merged()
        self.seen["delivery"] = dict(merge=self.seen["merge"], applicable=False)
        self.assertEqual(self.tick(3)["action"], "merged")
        self.cfg.pop("window")
        self.assertEqual(self.tick(900)["action"], "already released")

    def test_held_or_stale_never_advances(self):
        for count, update in enumerate(({"held": True}, {"held": None}, {"reviewed": False},
                                        {"contains_main": False}, {"conflict": True}, {"excluded_changes": ["x"]})):
            original = self.snap
            self.snap = dict(original, **update)
            result = self.tick(900 * count)
            self.assertIn("decision", result)
            self.assertEqual(self.calls.pop(), "capture")
            self.snap = original
        self.assertFalse(self.calls)
        self.tick(5400)
        self.snap["integration"] = "6" * 40
        self.assertEqual(self.restart(6300)["action"], "stale")
        self.assertEqual(self.calls[-2:], [("observe", 27), "capture"])
        self.cfg.update(source="different")
        self.assertEqual(self.tick(7200)["action"], "verification mismatch")

    def test_revoked_ownership_blocks_even_an_approved_active_pr(self):
        self.tick()
        self.snap.update(owned=False, admitted=True, checks=True, protection=True, review_current=True,
                         tested_tree=True, pr={"number": 27, "head": self.snap["integration"], "base": self.snap["main"]})
        self.calls.clear()
        self.assertEqual(self.restart(1)["action"], "release hold")
        self.snap.pop("pr")
        self.assertEqual(self.tick(2)["action"], "release hold")
        self.snap["owned"] = True
        self.seen["owned"] = False
        self.assertEqual(self.tick(3)["action"], "release hold")
        self.assertFalse([c for c in self.calls if isinstance(c, tuple) and c[0] != "observe"])
        self.seen["owned"] = True
        self.tick(4)
        self.assertEqual(self.calls[-1][0], "merge")

    def retirement(self):
        return dict(state="retired", pr=27, verified=True, closed=True, merged=False, pending=False,
                    occupied=False, base=self.snap["main"], head=self.snap["integration"], tree=self.snap["tree"],
                    repository=self.cfg["repository"], source=self.cfg["source"], target=self.cfg["target"])

    def test_verified_retirement_only_after_drift_and_never_republishes_old_work(self):
        self.tick()
        old = self.snap.copy()
        self.seen = self.retirement()
        self.assertEqual(self.tick(1)["action"], "stale")
        self.snap.update(integration="6" * 40, tree="7" * 40, held=True)
        self.assertEqual(self.tick(2)["action"], "release hold")
        self.snap.update(held=False)
        self.assertEqual(self.restart(3)["action"], "retired")
        self.assertEqual(self.restart(4)["action"], "not due")
        self.snap, new = old, self.snap
        self.assertEqual(self.tick(900)["action"], "retired")
        self.snap, self.reply["pr"] = new, 28
        self.assertEqual(self.restart(1800)["pr"], 28)
        self.assertEqual(self.calls[-1][0], "publish")

    def test_retirement_requires_exact_authenticated_closure_and_no_pending_effects(self):
        self.tick()
        proof = self.retirement()
        self.snap.update(integration="6" * 40, tree="7" * 40)
        self.calls.clear()
        for i, field in enumerate(("verified", "closed", "merged", "pending", "occupied", "repository",
                                   "source", "target", "pr", "head", "base", "tree"), 1):
            with self.subTest(field=field):
                self.seen = dict(proof)
                self.seen.pop(field)
                self.assertEqual(self.tick(i)["action"], "verification mismatch")
        for i, change in enumerate(({"pending": True}, {"merged": True}, {"verified": 1},
                                    {"occupied": True}, {"head": self.snap["integration"]}), 100):
            self.seen = dict(proof, **change)
            self.assertEqual(self.tick(i)["action"], "verification mismatch")
        self.seen = {"state": "held", "pr": 27, "clear": True}
        self.assertEqual(self.restart(901)["action"], "release hold")
        self.assertFalse([c for c in self.calls if isinstance(c, tuple) and c[0] != "observe"])

    def test_same_head_different_pr_or_already_released_cannot_advance(self):
        foreign = dict(number=901, head=self.snap["integration"], base=self.snap["main"])
        self.snap["pr"] = foreign
        self.assertEqual(self.tick()["action"], "occupied")
        self.snap.pop("pr")
        self.tick(900)
        self.snap["pr"] = foreign
        self.assertEqual(self.tick(901)["action"], "stale")
        self.snap.pop("pr")
        self.snap["already_released"] = True
        self.assertEqual(self.tick(902)["action"], "stale")
        self.assertEqual(len([c for c in self.calls if isinstance(c, tuple) and c[0] != "observe"]), 1)

    def test_occupied_does_not_adopt_a_foreign_pr(self):
        self.reply.update(pr=901, action="occupied", clear=True, owned=False)
        self.assertNotIn("pr", self.tick())
        self.reply = dict(pr=27, action="validating")
        self.assertEqual(self.restart(900)["pr"], 27)
        self.assertNotIn(("observe", 901), self.calls)

    def test_assistant_reports_once_with_all_implementation_slots_occupied(self):
        workers = [{"issue": str(i), "worker_pid": i + 1, "active_implementation": True} for i in range(4)]
        count = runpy.run_path(str(Path(__file__).with_name("queue_policy.py")))["implementation_count"]
        calls = []
        self.cfg.update(release_assistant=True)
        self.snap.update(reviewed=False, private_notes="private", credentials="private", slots=workers)

        def assist(payload):
            calls.append((payload.copy(), count(workers, pinned=True)))
            payload["reviewed"] = True
            return "a" * 64

        check = self.tick(assist=assist)
        self.assertEqual(check["action"], "refresh_or_review")
        self.assertEqual(check["assistant"], {"state": "assessed", "receipt": "a" * 64})
        self.assertEqual(self.calls, ["capture"])
        self.assertEqual(calls, [(dict(repository="org/project", source="next", target="stable",
                                       head="1" * 40, base="2" * 40, tree="3" * 40, count=2, reviewed=False), 4)])
        self.snap.update(reviewed=True)
        module = runpy.run_path(str(Path(__file__).with_name("release_schedule.py")))
        result = self.tick(900, module["tick"], assist=assist)
        self.assertEqual(result["pr"], 27)
        self.assertEqual(result["assistant"], check["assistant"])
        self.assertEqual(self.tick(901, assist=assist)["assistant"], check["assistant"])
        self.assertEqual(len(calls), 1)
        self.assertEqual(count(workers, pinned=True), 4)
        self.assertNotIn("private", "".join(p.read_text() for p in self.store.glob("*.json")))

    def test_assistant_ignores_held_foreign_stale_and_empty_snapshots(self):
        requests = []
        initial = self.snap
        cases = [dict(held=True), dict(occupied=True), dict(contains_main=False), dict(conflict=True),
                 dict(excluded_changes=["private"]), dict(count=0), dict(already_released=True),
                 dict(owned=False), dict(pr={"number": 27}), dict(held=None), dict(reviewed="true")]
        self.cfg.update(release_assistant=True)
        for index, fields in enumerate(cases):
            self.snap = dict(initial, **fields)
            self.assertNotIn("assistant", self.tick(900 * index, assist=requests.append))
        self.assertEqual(requests, [])
        self.snap = initial
        self.cfg.update(release_assistant=1)
        self.assertEqual(self.tick(12000, assist=requests.append)["pr"], 27)
        self.cfg.update(release_assistant=True)
        self.snap.update(main="5" * 40)
        self.assertEqual(self.tick(12001, assist=requests.append)["action"], "stale")
        self.assertEqual(requests, [])

    def test_ambiguous_assistant_reply_and_bad_output_never_grant_review(self):
        self.cfg.update(release_assistant=True)
        self.snap.update(reviewed=False)
        requests = []

        def timeout(payload):
            requests.append(payload)
            raise TimeoutError("private")

        self.assertEqual(self.tick(assist=timeout)["assistant"], {"state": "unavailable"})
        self.assertEqual(self.tick(900, assist=timeout)["action"], "refresh_or_review")
        self.assertEqual(len(requests), 1)
        self.snap.update(tree="6" * 40, integration="7" * 40)
        result = self.tick(1800, assist=lambda _: {"decision": "private", "reviewed": True})
        self.assertEqual(result["assistant"], {"state": "unavailable"})
        self.assertEqual(result["action"], "refresh_or_review")
        self.snap.update(reviewed=True)
        self.assertEqual(self.tick(2700, assist=timeout)["pr"], 27)
        self.assertEqual(len(requests), 1)
        self.assertNotIn("private", "".join(p.read_text() for p in self.store.glob("*.json")))

    def test_interrupted_assistant_never_duplicates_across_restart(self):
        self.cfg.update(release_assistant=True)

        def interrupted(payload):
            raise KeyboardInterrupt()

        with self.assertRaises(KeyboardInterrupt):
            self.tick(assist=interrupted)
        result = self.tick(1, assist=interrupted)
        self.assertEqual(result["assistant"], {"state": "reserved"})
        self.assertEqual(result["pr"], 27)

    def test_assistant_and_failure_triage_share_one_slot_across_targets(self):
        self.cfg.update(release_assistant=True)
        other = dict(self.cfg, target="other")
        third = dict(self.cfg, target="third")
        self.tick(entry=lambda cfg, *a, **kw: tick(other, *a, **kw))
        self.seen.update(state="failed", failure=dict(kind="validation", run_id=7, attempt=1))
        results = []
        launches = []

        def assist(payload):
            launches.append(payload)
            results.append(self.tick(1, entry=lambda cfg, *a, **kw: tick(other, *a, **kw)))
            results.append(self.tick(1, entry=lambda cfg, *a, **kw: tick(third, *a, **kw),
                                     assist=launches.append))
            return "b" * 64

        self.assertEqual(self.tick(1, assist=assist)["assistant"]["state"], "assessed")
        self.assertEqual(len(launches), 1)
        self.assertEqual(results[0]["action"], "unresolved failure")
        self.assertFalse(self.handoffs)
        self.assertEqual(results[1]["assistant"], {"state": "busy"})
        self.assertEqual(results[1]["pr"], 27)
        self.tick(2, entry=lambda cfg, *a, **kw: tick(other, *a, **kw))
        self.assertEqual(len(self.handoffs), 1)

    def test_interrupted_handoff_keeps_adopted_pr_before_source_drift(self):
        self.reply.update(failure=dict(kind="validation", run_id=15, attempt=1))

        def crash(_):
            raise KeyboardInterrupt()

        with self.assertRaises(KeyboardInterrupt):
            self.tick(handoff=crash)
        self.snap.update(integration="6" * 40)
        self.calls.clear()
        result = self.restart(300)
        self.assertEqual(result["action"], "stale")
        self.assertEqual(result["pr"], 27)
        self.assertEqual(self.calls, [("observe", 27), "capture"])

    def test_interrupted_handoff_keeps_verified_merge(self):
        self.tick()
        self.merged()
        self.seen.update(state="failed", failure=dict(kind="delivery", run_id=16, attempt=1))

        def crash(_):
            raise KeyboardInterrupt()

        with self.assertRaises(KeyboardInterrupt):
            self.tick(1, handoff=crash)
        self.seen = dict(pr=27, state="pending")
        result = self.restart(2)
        self.assertEqual(result["merge"], "4" * 40)
        self.assertEqual(result["action"], "release hold")

    def test_interrupted_merge_recovers_from_owned_pr_in_first_capture(self):
        self.snap.update(owned=True, admitted=True, checks=True, protection=True, review_current=True,
                         tested_tree=True, pr={"number": 27, "head": self.snap["integration"], "base": self.snap["main"]})

        def interrupted(snapshot, action):
            self.assertEqual(action, "merge")
            raise KeyboardInterrupt()

        with self.assertRaises(KeyboardInterrupt):
            self.tick(advance=interrupted)
        self.merged()
        self.snap["main"] = self.seen["merge"]
        self.calls.clear()
        result = self.restart(30)
        self.assertEqual(result["action"], "merged")
        self.assertEqual(result["pr"], 27)
        self.assertEqual(self.calls, [("observe", 27)])

    def test_malformed_existing_pr_never_publishes_or_launches_assistant(self):
        self.cfg.update(release_assistant=True)
        launches = []
        self.snap.update(owned=True)
        partial = dict(head=self.snap["integration"], base=self.snap["main"])
        for index, pr in enumerate(({}, [], False, partial, dict(partial, number=True), dict(partial, number=0))):
            self.snap["pr"] = pr
            self.assertEqual(self.tick(900 * index, assist=launches.append)["action"], "stale")
        self.assertFalse(launches)
        self.assertEqual(self.calls, ["capture"] * 6)

    def test_failure_handoff_once_per_snapshot_even_after_new_attempt(self):
        self.tick()
        self.seen.update(state="failed", failure={"kind": "validation", "run_id": 10, "attempt": 1,
                                                "credential": "excluded", "body": "untrusted"})
        self.assertEqual(self.tick(1)["decision"], "triage-record")
        self.seen["failure"]["attempt"] = 2
        self.assertEqual(self.restart(2)["decision"], "triage-record")
        self.assertEqual(len(self.handoffs), 1)
        self.assertEqual(self.handoffs[0]["run_id"], 10)
        self.assertNotIn("credential", self.handoffs[0])
        self.assertNotIn("untrusted", "".join(p.read_text() for p in self.store.glob("*.json")))

    def test_ambiguous_handoff_cannot_requeue_or_change_authority(self):
        self.tick()
        self.seen.update(state="failed", failure=dict(kind="validation", run_id=1, attempt=1, pr=999))
        self.tick(1)
        self.assertFalse(self.handoffs)
        self.seen["failure"]["pr"] = 27

        def uncertain(payload):
            self.handoffs.append(payload)
            raise TimeoutError()

        self.assertEqual(self.tick(2, handoff=uncertain)["action"], "unresolved failure")
        self.restart(3)
        self.assertEqual(len(self.handoffs), 1)

    def test_delivery_handoff_requires_verified_merge(self):
        self.tick()
        self.seen.update(state="failed", failure={"kind": "delivery", "run_id": 11, "attempt": 2})
        self.tick(1)
        self.assertFalse(self.handoffs)
        self.merged()
        self.seen.update(state="failed")
        self.tick(2)
        self.assertEqual(self.handoffs[0]["merge"], self.seen["merge"])

    def test_lost_reply_backoff_and_reconciliation(self):
        def lost(*args):
            self.calls.append("lost")
            raise TimeoutError("private")

        self.assertEqual(self.tick(advance=lost)["action"], "backoff")
        self.assertEqual(self.restart(59)["action"], "backoff")
        self.tick(60, advance=lost)
        self.assertEqual(self.restart(359)["action"], "backoff")
        self.assertEqual(self.tick(360, advance=lost)["action"], "observation unavailable")
        self.assertEqual(self.restart(9999)["action"], "observation unavailable")
        self.assertEqual(self.calls.count("lost"), 3)
        self.assertNotIn("private", json.dumps([p.read_text() for p in self.store.glob("*.json")]))

    def test_exhaustion_survives_failed_owner_decision_and_restart(self):
        self.tick()
        failures, decisions = [], []

        def unavailable(snapshot, pr):
            failures.append(pr)
            raise TimeoutError("private provider response")

        def escalate(snapshot, reason, pr):
            decisions.append((snapshot["tree"], reason, pr))
            raise OSError("private escalation failure")

        for after in (1, 61, 361, 661, 961):
            result = self.tick(after, observe=unavailable, decision=escalate)
        self.assertEqual(failures, [27] * 3)
        self.assertEqual(decisions, [(self.snap["tree"], "observation unavailable", 27)])
        self.assertEqual(result["action"], "observation unavailable")
        self.assertTrue(result["decision_unavailable"])
        self.assertNotIn("decision", result)
        self.assertEqual(self.restart(1000), result)
        self.assertNotIn("private", "".join(p.read_text() for p in self.store.glob("*.json")))

    def test_crash_during_escalation_cannot_reopen_target(self):
        def lost(*args):
            raise TimeoutError

        def interrupted(*args):
            raise KeyboardInterrupt

        for after in (0, 60):
            self.assertEqual(self.tick(after, advance=lost)["action"], "backoff")
        with self.assertRaises(KeyboardInterrupt):
            self.tick(360, advance=lost, decision=interrupted)
        self.calls.clear()
        self.assertEqual(self.restart(900)["action"], "observation unavailable")
        self.assertFalse(self.calls)

    def test_closed_window_keeps_unresolved_publication_errors(self):
        self.check_window_budget(adopted=False)

    def test_pending_pr_outside_window_does_not_clear_advance_errors(self):
        self.tick()
        self.check_window_budget(adopted=True)

    def check_window_budget(self, adopted):
        self.cfg["window"] = {"start": "02:00", "end": "02:05"}
        attempts = []

        def lost(snap, action):
            attempts.append(action)
            raise TimeoutError

        for day in (0, 86400):
            self.assertEqual(self.tick(day + 1, advance=lost)["action"], "backoff")
            self.calls.clear()
            self.assertEqual(self.restart(day + 301)["action"], "outside window")
            self.assertEqual(self.calls, [("observe", 27)] if adopted else [])
        result = self.tick(172801, advance=lost)
        self.assertEqual(result["action"], "observation unavailable")
        self.assertEqual(self.restart(259201), result)
        self.assertEqual(len(attempts), 3)

    def test_failed_review_notification_respects_interval(self):
        self.snap["reviewed"] = False

        def unavailable(*args):
            raise OSError

        result = self.tick(decision=unavailable)
        self.assertEqual(result["action"], "refresh_or_review")
        self.assertTrue(result["decision_unavailable"])
        self.assertEqual(self.restart(1)["action"], "not due")
        self.assertEqual(self.restart(900)["decision"], "decision-refresh_or_review")

    def test_different_targets_have_independent_slots(self):
        self.tick()
        self.cfg["target"] = "other"
        self.tick(1)
        self.assertEqual([c[0] for c in self.calls if isinstance(c, tuple)], ["publish", "publish"])

    def test_closed_window_never_advertises_expired_retry(self):
        self.cfg["window"] = {"start": "02:00", "end": "02:05"}

        def lost(*args):
            raise TimeoutError

        self.assertEqual(self.tick(advance=lost)["next_due"], self.now + 60)
        skipped = self.restart(301)
        self.assertEqual(skipped["action"], "outside window")
        self.assertEqual(skipped["snapshot"]["tree"], self.snap["tree"])
        self.assertNotIn("next_due", skipped)
        self.assertEqual(self.tick(86400, advance=lost)["next_due"], self.now + 86700)
