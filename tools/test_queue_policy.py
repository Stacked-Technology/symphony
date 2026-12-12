from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import queue_policy as policy
from release_evidence import bind_release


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

    def test_retry_protects_scope_without_spending_implementation_capacity(self):
        work = [row("pause", priority=1, resources=["Client/State"]), row("same", group="pause"),
                row("near", resources=["client/state"]), row("fill", "backlog"), row("later", "backlog")]
        work += [row(key, priority=2) for key in "abcd"]
        plan = policy.schedule(work, 4, [], retrying=["pause"])
        self.assertEqual(plan["start"], list("abcd"))
        self.assertEqual(plan["promote"], [])
        self.assertEqual(plan["waiting"]["pause"], "retry backoff")
        for name in ("near", "same"):
            self.assertEqual(plan["waiting"][name], "overlap")
        self.assertEqual(policy.schedule(work, 1, [])["start"], ["pause"])
        busy = policy.schedule(work, 4, ["pause", "a"], retrying=["pause", "b"])
        self.assertEqual(busy["start"], ["c", "d"])
        self.assertNotIn("pause", busy["waiting"])
        self.assertEqual(policy.schedule(work[:-1], 4, [], retrying=["pause"])["promote"], ["fill"])

    def test_an_unselected_bridge_cannot_combine_independent_scopes(self):
        for state in ("todo", "backlog"):
            work = [row(key, state, resources=["file/" + key], priority=2) for key in "abcd"]
            bridge = row("bridge", "backlog", resources=["file/" + key for key in "abcd"], priority=1)
            action = "start" if state == "todo" else "promote"
            for hold in (dict(dependencies_clear=False), dict(hold="approval")):
                plan = policy.schedule(work + [dict(bridge, **hold)], 4, [])
                self.assertEqual(plan[action], list("abcd"))
            self.assertEqual(policy.schedule(work + [bridge], 4, ["bridge"])[action], [])
            plan = policy.schedule(work + [bridge], 4, [])
            self.assertEqual(plan[action], list("abcd") if state == "todo" else ["bridge"])

    def test_submitted_scope_reserves_only_conflicting_work(self):
        queued = [row("held", hold="submitted", reserve_scope=True, resources=["file"]),
                  row("same", resources=["FILE"]), row("reserved", reserve_scope=True),
                  row("free"), row("fill", "backlog")]
        plan = policy.schedule(queued, 2, [])
        self.assertEqual(plan["start"], ["free"])
        self.assertEqual(plan["promote"], ["fill"])
        self.assertEqual(plan["waiting"], {"held": "submitted", "same": "overlap", "reserved": "reserved scope"})

    def test_preflight_skips_are_replaced_once_and_unknown_writes_reserved(self):
        items = [row(key) for key in "ab"] + [row(key, "backlog") for key in "cdefghi"]
        calls = []
        def check(key):
            calls.append(key)
            return dict(a=False, c=None, d=False, f=False).get(key, True)
        plan = policy.prepare_dispatch(items, 4, [], readback=check, promote=check)
        self.assertEqual(calls, list("abcdefg"))
        self.assertEqual(plan["start"], ["b"])
        self.assertEqual(plan["promote"], ["e", "g"])
        self.assertEqual(plan["pending"], {"c": "promote"})
        self.assertEqual(plan["idle"], 0)
        self.assertTrue(all("hold" not in item for item in items))
        with self.assertRaises(ValueError):
            policy.prepare_dispatch(items + items, 4, [], readback=check, promote=check)
        self.assertEqual(calls, list("abcdefg"))

    def test_missing_readback_preserves_todo_precedence_and_caps_backoff(self):
        items = [row(key) for key in "abcd"] + [row("fill", "backlog")]
        plan = policy.prepare_dispatch(items, 4, [], readback=lambda k: True if k != "a" else None,
                                       promote=lambda _: self.fail("unnecessary promotion"))
        self.assertEqual(plan["start"], list("bcd"))
        self.assertEqual(plan["pending"], {"a": "start"})
        receipt = None
        for wait in (30, 90, 300, 300):
            receipt = policy.readback_delay("one", receipt, 100)
            self.assertEqual(receipt["until"], 100 + wait)
        self.assertEqual(policy.readback_delay("two", receipt, 100)["until"], 130)

    def test_counts_require_current_unique_issue_process_and_runtime(self):
        worker = dict(issue="a", worker_pid=11, active_implementation=True)
        for conflict in (dict(issue="b"), dict(worker_pid=12), dict(issue=None, task="a", worker_pid=None)):
            slots = [worker.copy(), dict(worker, **conflict, active_implementation=False)]
            self.assertEqual(policy.implementation_count(slots, pinned=True), 0)
            self.assertFalse(any(row["active_implementation"] for row in slots))
        for alias in ("b", " "):
            slots = [worker.copy(), dict(worker, issue=alias, task="a", worker_pid=12)]
            self.assertEqual(policy.implementation_count(slots, pinned=True), 0)
        self.assertEqual(policy.implementation_count([dict(worker, task="a")], pinned=True), 1)
        for invalid in (dict(worker_pid=True), dict(worker_pid=0), dict(worker_pid="11"),
                        dict(issue=" "), dict(issue=None), dict(active_implementation=1)):
            self.assertEqual(policy.implementation_count([dict(worker, **invalid)], pinned=True), 0)
        self.assertEqual(policy.implementation_count([worker.copy()], pinned=1), 0)
        slots = [dict(worker, issue=name, worker_pid=i) for i, name in enumerate("abcd", 1)]
        self.assertEqual(policy.implementation_count(slots, pinned=True), 4)

    def test_idle_reasons_are_distinct_and_exclude_dispatches(self):
        self.assertEqual(policy.wait_details({"x": "dependency", "y": "retry"}, {"x": "scope", "z": ""},
                                             {"x": "dependency"}, excluded=["y"]), {"x": ["dependency", "scope"]})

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
        proof = dict(issue, merge="b"*40, member="a"*40, target="branch",
                     contained=True, member_verified=True)
        self.assertFalse(policy.eligible_done(issue, review, proof))
        self.assertTrue(policy.eligible_done(issue, dict(review, requires="merge"), proof))
        for key in ("scope", "interval", "repository", "id"):
            self.assertFalse(policy.eligible_done(issue, dict(review, requires="merge"),
                                                  dict(proof, **{key: "old"})))
        proof["release"] = dict(merge="b"*40, id="uuid", applied_scope=["api"], verified=True)
        self.assertFalse(policy.eligible_done(issue, dict(review, requires="production"), proof))
        proof["release"]["live_validated"] = True
        self.assertFalse(policy.eligible_done(issue, review, proof))

        def resolve(source, component):
            return dict(repository="test", source=source, component=component, outcome="applied",
                        run=1, attempt=1, artifact=1, digest="sha256:" + "e"*64)
        proof["release"] = bind_release(review, proof, "d"*40, resolve=resolve,
                                        covers=lambda *_: True, validate=lambda message: True)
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
