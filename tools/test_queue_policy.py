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

    def test_unseen_urgent_todos_cannot_displace_confirmed_starts(self):
        missing = [row(key, priority=1, awaiting_snapshot=True) for key in "abcd"]
        ready = [row("later", priority=3), row("fast", priority=3, fast=True),
                 row("urgent", priority=1), row("repair", "resume", priority=2)]
        calls = []
        def confirm(key):
            calls.append(key)
            return True

        plan = policy.prepare_dispatch(missing + ready + [row("fill", "backlog")], 4, [],
                                      readback=confirm,
                                      promote=lambda _: self.fail("excess promotion"))
        self.assertEqual(plan["start"], ["urgent", "repair", "fast", "later"])
        self.assertEqual(calls, plan["start"])
        for item in missing:
            self.assertIn("readback", plan["waiting"][item["id"]])
        restored = [dict(item, awaiting_snapshot=False) for item in missing]
        self.assertEqual(policy.schedule(restored + ready, 4, [])["start"], list("abcd"))

    def test_unseen_todo_preserves_only_higher_ranked_direct_conflicts(self):
        unseen = row("missing", priority=1, fast=True, awaiting_snapshot=True, resources=["FILE/a"])
        bridge = row("bridge", priority=1, awaiting_snapshot=True, resources=["file/a", "file/b"])
        lower = row("conflict", priority=1, resources=["file/a"])
        ready = [row(key, priority=2, resources=["file/" + key]) for key in "bcde"]
        work = [unseen, bridge, lower] + ready
        plan = policy.schedule(work, 4, [])
        self.assertEqual(plan["start"], list("bcde"))
        self.assertEqual(plan["waiting"]["conflict"], "overlap")
        self.assertEqual(plan["waiting"]["bridge"], "overlap")
        changed = [dict(unseen, priority=3), lower] + ready
        self.assertEqual(policy.schedule(changed, 4, [])["start"], ["conflict","b","c","d"])

    def test_unseen_todos_limit_only_independent_backlog_promotions(self):
        missing = row("unseen", priority=1, awaiting_snapshot=True, resources=["files/part"])
        items = [missing, dict(missing, id="also-unseen"), row("ready"), row("busy"),
                 row("stale", "backlog", awaiting_snapshot=True),
                 row("collision", "backlog", resources=["files/PART"]), row("other", "backlog")]
        plan = policy.schedule(items, 4, ["busy"])
        self.assertEqual(plan["start"], ["ready"])
        self.assertEqual(plan["waiting"]["collision"], "overlap")
        self.assertEqual(plan["promote"], ["other"])
        self.assertFalse(policy.schedule(items, 3, ["busy"])["promote"])
        self.assertEqual(policy.schedule(items, 3, ["busy"], retrying=["unseen"])["promote"], ["other"])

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
        current = dict(issue, completion_binding="a"*64)
        bound = dict(review, requires="merge", completion_binding="a"*64)
        self.assertTrue(policy.eligible_done(current, bound, proof))
        self.assertFalse(policy.eligible_done(issue, bound, proof))
        self.assertFalse(policy.eligible_done(current, dict(review, requires="merge"), proof))
        for binding in ("b"*64, "a"*63, None, True):
            self.assertFalse(policy.eligible_done(dict(current, completion_binding=binding), bound, proof))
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


class IntendedPullsTest(unittest.TestCase):
    def setUp(self):
        self.a = dict(number=11, head="a"*40, base="b"*40, merge="c"*40, member="d"*40,
                      branch="symphony-batches/" + "a"*40)
        self.b = dict(number=12, head="e"*40, base=self.a["merge"], merge="f"*40, member="1"*40,
                      branch="symphony-batches/" + "e"*40)
        self.pin = dict(branch=self.a["branch"], number=11, changeset=self.a["member"])
        self.expected = [self.pin, {"batch": True}]

    def test_exact_set_and_each_covered_closure_are_required(self):
        records = [self.b, self.a]
        merges = [self.a["merge"], self.b["merge"]]
        self.assertTrue(policy.verified_pull_set(self.expected, records, accepted_merges=merges,
                                                covered=[22, 33], cleaned=[33, 22]))
        self.assertFalse(policy.verified_pull_set(self.expected, records[:1]))
        self.assertFalse(policy.verified_pull_set(self.expected[:1], records))
        self.assertFalse(policy.verified_pull_set([], []))
        for change in (dict(accepted_merges=[]), dict(accepted_merges=merges[:1]),
                       dict(accepted_merges=merges[:1]*2), dict(accepted_merges=["2"*40, merges[1]]),
                       dict(covered=[22]), dict(cleaned=[22]), dict(covered=[22, 33], cleaned=[22]),
                       dict(covered=[11], cleaned=[11]), dict(covered=[True], cleaned=[True])):
            self.assertFalse(policy.verified_pull_set(self.expected, records, **change))

    def test_numbered_proof_cannot_fill_a_second_pin_or_wildcard(self):
        records = [self.a, self.b]
        for pin in (dict(self.pin, number=True), dict(self.pin, number=12), dict(self.pin, branch="other"),
                    dict(self.pin, changeset=self.b["member"]), {"batch": True}, {"batch": 1}):
            self.assertFalse(policy.verified_pull_set([{"batch": True}, pin], records))
        for field in ("number", "member", "merge"):
            self.assertFalse(policy.verified_pull_set(self.expected, [self.a, dict(self.b, **{field:self.a[field]})]))
        for change in (dict(head="0"*40), dict(branch="unrelated"), dict(base=None), dict(member=""), dict(number=False)):
            self.assertFalse(policy.verified_pull_set(self.expected, [self.a, dict(self.b, **change)]))

    def test_two_merges_cannot_reuse_one_native_batch(self):
        reused = dict(self.b, head=self.a["head"], branch=self.a["branch"])
        proofs = [self.a, reused]
        self.assertFalse(policy.verified_pull_set(self.expected, proofs))
        self.assertFalse(policy.verified_pull_set(self.expected, proofs,
                                                  accepted_merges=[p["merge"] for p in proofs]))

    def test_numbered_pins_precede_branch_discovery(self):
        solo = {"branch": "reviewed/topic"}
        repeated = [dict(p, **solo) for p in (self.a, self.b)]
        self.assertFalse(policy.verified_pull_set([solo, solo], repeated))
        self.assertTrue(policy.verified_pull_set([solo, dict(solo, number=11)], repeated))


class CompletionBindingTest(unittest.TestCase):
    def setUp(self):
        self.context = dict(repository="sample/project", stage="stage", issue="T-1",
                            tracker_id="one", interval="2025-01-02T00:00:00Z")
        self.owner = dict(identifier="T-1", pulls=[{"batch": True}])
        self.posted = dict(issue="T-1", id="one", base="a"*40, head="b"*40, state="submitted")
        self.claim = dict(identifier="T-1", confirmed_at="2025-01-01T00:00:00Z",
                          state_started_at="older", progress_started_at=self.context["interval"])

    def bind(self, *, owner=None, posted=None, claim=None, repair=None, **changed):
        return policy.completion_binding(self.owner if owner is None else owner,
                                         self.posted if posted is None else posted,
                                         repair, self.claim if claim is None else claim,
                                         **dict(self.context, **changed))

    def test_new_submission_in_same_interval_invalidates_old_review(self):
        prior = self.bind()
        self.assertRegex(prior, r"^[0-9a-f]{64}$")
        self.assertEqual(prior, self.bind(posted=dict(reversed(list(self.posted.items())))))
        for delta in (dict(head="c"*40), dict(base="d"*40)):
            changed = self.bind(posted=dict(self.posted, **delta))
            self.assertIsNotNone(changed)
            self.assertNotEqual(prior, changed)
        for pin in (dict(covered=[33]), dict(accepted_merges=["f"*40]),
                    dict(pulls=[{"number": 72, "branch": "reviewed/topic"}, {"batch": True}])):
            self.assertNotEqual(prior, self.bind(owner=dict(self.owner, **pin)))
        self.assertNotEqual(prior, self.bind(claim=dict(self.claim, confirmed_at="new")))
        self.assertNotEqual(prior, self.bind(repository="elsewhere"))
        self.assertNotEqual(prior, self.bind(stage="elsewhere"))

    def test_incomplete_or_mismatched_inputs_hold(self):
        for field, obj, edits in (
            ("claim", self.claim, [dict(identifier="T-2"), dict(confirmed_at=True),
                                   dict(assignee="other"), dict(progress_started_at="reopened")]),
            ("posted", self.posted, [dict(issue="T-2"), dict(id="two"), dict(state="running"),
                                     dict(head="short"), dict(base=self.posted["head"])]),
            ("owner", self.owner, [dict(pulls=[]), dict(pulls=[None]), dict(identifier="T-2")])
        ):
            for edit in edits:
                self.assertIsNone(self.bind(**{field: dict(obj, **edit)}))
        for field in self.context:
            self.assertIsNone(self.bind(**{field: ""}))
        self.assertIsNone(self.bind(interval="older"))
        self.assertIsNone(self.bind(tracker_id="two"))

    def test_repair_requires_matching_reservation_and_new_submission(self):
        repair = dict(self.context, verified=True, lineage_verified=True,
                      source="c"*40, member="d"*40, head="e"*40)
        claim = dict(self.claim, repair_claim=repair["head"], repair_count=1)
        reviewed = self.bind(repair=repair, claim=claim)
        self.assertIsNotNone(reviewed)
        self.assertNotEqual(reviewed, self.bind())
        self.assertIsNone(self.bind(claim=claim))
        self.assertIsNone(self.bind(repair=repair))
        self.assertIsNone(self.bind(claim=dict(self.claim, repair_count=1)))
        for key in ("verified", "lineage_verified", "source", "member", "head", *self.context):
            self.assertIsNone(self.bind(claim=claim, repair=dict(repair, **{key: None})))
        for key in ("source", "member", "head"):
            self.assertIsNone(self.bind(claim=claim, repair=repair,
                                        posted=dict(self.posted, head=repair[key])))
        self.assertNotEqual(reviewed, self.bind(claim=claim, repair=dict(repair, attempt=2)))
