from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import queue_policy as policy


def row(key, state="todo", **extra):
    return dict({"id": key, "state": state, "group": key, "actionable": True,
                 "dependencies_clear": True}, **extra)


class QueueTest(unittest.TestCase):
    def test_fast_breaks_ties_without_overtaking_a_higher_priority(self):
        items = [row("first", priority=2), row("later", priority=2, fast=True),
                 row("urgent", priority=1), row("blocked", priority=1, fast=True, dependencies_clear=False)]
        self.assertEqual(policy.schedule(items, 3, [])["start"], ["urgent", "later", "first"])

    def test_recovery_and_fill_only_the_shortfall(self):
        work = [row("live", "resume"), row("stale", "resume"), row("review", hold="review"),
                row("waiting", dependencies_clear=False), row("overlap", group="live"),
                row("plan", "backlog", actionable=False), row("x", "backlog", priority=1),
                row("fast", "backlog", priority=1, fast=True), row("later", "backlog")]
        result = policy.schedule(work, 4, ["live", "surviving-lock"])
        self.assertEqual(result["start"], ["stale"])
        self.assertEqual(result["promote"], ["fast"])
        self.assertEqual(result["waiting"]["overlap"], "overlap")
        self.assertEqual(result["waiting"]["waiting"], "dependency")
        self.assertEqual(policy.schedule(work, 2, ["live", "stale"])["promote"], [])
        self.assertEqual(policy.schedule(work[:5], 4, ["live"])["idle"], 2)

    def test_failed_batches_stay_out_of_other_plans(self):
        def entry(key, path, **attrs):
            return dict(id=key, paths=[path], dependencies=[], priority=1, **attrs)
        entries = [entry("a", "ui"), entry("b", "ui"), entry("c", "api"),
                   entry("d", "ops", hold="ci"), entry("e", "cli")]
        self.assertEqual([[i["id"] for i in batch] for batch in policy.independent_batches(entries, 2)],
                         [["a", "c"], ["b", "e"]])

    def test_repair_is_exclusive_and_ambiguous_retry_is_reconciled(self):
        event = dict(repository="test", stage="validation", run_id=123, attempt=2, verified=True,
                     head="a"*40, finished=100, kind="transient", retries=0)
        calls = []
        with TemporaryDirectory() as tmp:
            send = lambda *args: calls.append(args)
            self.assertEqual(policy.act_once(tmp, event, 159, send), "backoff")
            self.assertEqual(policy.act_once(tmp, event, 160, send), "retry")
            self.assertEqual(policy.act_once(tmp, event, 500, send), "reconcile")
            self.assertEqual(policy.failure_action(dict(event, retries=2), 9999), "exhausted")
            repair = dict(event, kind="code", issue="EX-1", criteria=["restore fixture"])
            self.assertEqual(policy.act_once(tmp, repair, 161, send), "repair")
            self.assertEqual(policy.act_once(tmp, dict(repair, run_id=124), 165, send), "reconcile")
            self.assertEqual(policy.failure_action(dict(repair, verified=False), 162), "unverified")
            self.assertEqual(len(calls), 2)
            self.assertEqual(len(list(Path(tmp).glob("*.json"))), 2)

    def test_full_scope_is_bound_to_an_issue_and_continuous_claim(self):
        issue = dict(id="uuid", interval="start", scope="digest", repository="test")
        review = dict(issue, member="a"*40, target="branch", criteria={"one": "test receipt"},
                      requires="live", release_scope=["api"])
        proof = dict(id="uuid", repository="test", merge="b"*40, member="a"*40, target="branch",
                     contained=True, member_verified=True)
        self.assertFalse(policy.eligible_done(issue, review, proof))
        self.assertTrue(policy.eligible_done(issue, dict(review, requires="merge"), proof))
        proof["release"] = dict(merge="b"*40, id="uuid", applied_scope=["api"], verified=True)
        self.assertTrue(policy.eligible_done(issue, dict(review, requires="production"), proof))
        self.assertFalse(policy.eligible_done(issue, review, proof))
        proof["release"]["live_validated"] = True
        self.assertTrue(policy.eligible_done(issue, review, proof))
        for change in (dict(scope="new"), dict(interval="reopened"), dict(criteria={}), dict(id="other"),
                       dict(member="b"*40), dict(release_scope=["api","client"]), dict(target="main")):
            self.assertFalse(policy.eligible_done(issue, dict(review, **change), proof))
        for change in (dict(merge="c"*40), dict(id="other"), dict(member_verified=False), dict(contained=False)):
            self.assertFalse(policy.eligible_done(issue, review, dict(proof, **change)))

    def test_main_snapshot_never_advances_past_missing_evidence(self):
        snapshot = dict(contains_main=True, reviewed=True, integration="a", main="b")
        self.assertEqual(policy.release_action(snapshot), "publish")
        snapshot.update(pr=dict(head="a", base="b"))
        self.assertEqual(policy.release_action(snapshot), "admit")
        snapshot.update(admitted=True, protection=True, checks=True, review_current=True, tested_tree=True)
        self.assertEqual(policy.release_action(snapshot), "merge")
        for gate in ("checks","review_current","protection","tested_tree"):
            self.assertEqual(policy.release_action(dict(snapshot, **{gate: False})), "wait")
        self.assertEqual(policy.release_action(dict(snapshot, main="moved")), "stale")
        self.assertEqual(policy.release_action(dict(snapshot, conflict=True)), "owner_review")
