import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import queue_policy as policy


class RepairTest(unittest.TestCase):
    def setUp(self):
        candidate = dict(number=13, repository="org/repo", target="next",
                         head="a"*40, base="b"*40, tree="c"*40)
        self.failure = dict(verified=True, candidate=candidate, head=candidate["head"],
                            kind="code", run_id=30, attempt=2, repository="org/repo", stage="next")
        self.job = dict(run_id=30, run_attempt=2, head_sha=candidate["head"], status="completed",
                        conclusion="failure", name="suite", id=44,
                        steps=[dict(name="compile", conclusion="failure")])
        self.member = dict(issue="EX-1", head="d"*40, paths=["lib/source"])
        self.rules = {("suite", "compile"): (["lib/"], "Restore compilation and rerun tests.")}
        self.context = dict(repository="org/repo", stage="next", issue="EX-1", tracker_id="id", interval="t")
        self.posted = dict(issue="EX-1", id="id", state="submitted", head="e"*40)
        self.claim = dict(identifier="EX-1", confirmed_at="time", progress_started_at="t")

    def resolve(self, *jobs, **kwargs):
        return policy.identify_repair(
            kwargs.get("failure", self.failure),
            dict(jobs=list(jobs), total_count=kwargs.get("total", len(jobs))),
            kwargs.get("members", [self.member]), self.rules, summaries={("gate", "compile")})

    def test_reviewed_change_requires_live_exact_finding_and_changed_paths(self):
        posted = dict(self.posted, base="b"*40)
        receipt = dict(issue="EX-1", base=posted["base"], head=posted["head"], tree="c"*40)
        review = dict(self.context, **{k: receipt[k] for k in ("base", "tree", "head")},
                      verified=True, paths=["lib/test file"], finding="audit-1",
                      criteria="Exercise the retry after the first successful write.")

        def git(*args):
            return {"merge-base": posted["base"], "rev-parse": receipt["tree"],
                    "diff": "lib/test file\0other\0"}[args[0]]

        options = dict(repository="org/repo", stage="next", interval="t",
                       approved_paths={"lib/test file", "unchanged"}, git=git)

        def plan(finding, **kwargs):
            return policy.review_repair(posted, receipt, finding, **{**options, **kwargs})

        repair = plan(review)
        self.assertEqual(repair["member"], posted["head"])
        self.assertNotIn("run_id", repair)
        self.assertEqual(policy.failure_action(repair, 0), "repair")
        self.assertIsNone(policy.claim_repair(posted, repair, self.claim, **self.context))
        current = dict(self.context, current_review=review)
        claimed = policy.claim_repair(posted, repair, self.claim, **current)
        self.assertEqual(claimed["repair_count"], 1)
        self.assertIsNone(policy.claim_repair(posted, repair, claimed, **current))
        for change in (dict(verified=False), dict(tracker_id="other"), dict(issue="EX-2"),
                       dict(repository="other"), dict(stage="other"), dict(interval="other"),
                       dict(head="a"*40), dict(tree="e"*40), dict(base="f"*40), dict(finding=" "),
                       dict(paths=["unchanged"]), dict(paths=["other"]), dict(paths=["../file"]),
                       dict(paths=[]), dict(criteria=" ")):
            stale = dict(review, **change)
            self.assertIsNone(plan(stale))
            self.assertIsNone(policy.claim_repair(posted, repair, self.claim, current_review=stale, **self.context))
        self.assertIsNone(plan(review, git=lambda *args: "wrong tree"))
        self.assertIsNone(plan(review, git=lambda *args: "lib/test file" if args[0] == "diff" else git(*args)))
        self.assertIsNone(policy.review_repair(posted, dict(receipt, issue="EX-2"), review, **options))
        with tempfile.TemporaryDirectory() as directory:
            sent = []
            dispatch = lambda action, item: sent.append(item["head"])
            self.assertEqual(policy.act_once(directory, repair, 0, dispatch), "repair")
            other = plan(dict(review, finding="audit-2"))
            self.assertEqual(policy.act_once(directory, other, 0, dispatch), "reconcile")
            self.assertEqual(sent, [posted["head"]])
        review["paths"].append("other")
        self.assertIsNone(policy.claim_repair(posted, repair, self.claim, **current))

    def test_reopened_dependency_defers_only_the_same_bound_failure(self):
        scope = dict(id="id", interval="t", revision="rev", state="active", fingerprint="fp",
                     paths=["lib/source"], criteria={"retry": "Retry once"}, hold="dependency")
        failure = dict(self.failure, issue="EX-1")

        def check(row, previous=None, event=failure, submission=self.posted, claim=self.claim):
            return policy.repair_scope(row, event, submission, claim, active_state="active",
                                       previous=previous)

        binding, waiting = check(scope)
        self.assertTrue(waiting)
        self.assertEqual(check(scope, binding), (binding, True))
        resolved = dict(scope, hold=None)
        self.assertEqual(check(resolved, binding), (binding, False))
        for row in (dict(scope, hold="owner"), dict(scope, state="closed"), dict(scope, paths=[])):
            with self.assertRaises(ValueError):
                check(row)
        for change in (dict(paths=["lib/other"]), dict(interval="new"), dict(revision="new"),
                       dict(hold="approval"), dict(criteria={"retry": "Retry twice"})):
            with self.assertRaises(ValueError):
                check(dict(resolved, **change), binding)
        for change in (dict(event=dict(failure, run_id=31)), dict(claim=dict(self.claim, repair_count=1)),
                       dict(submission=dict(self.posted, head="a"*40))):
            with self.assertRaises(ValueError):
                check(resolved, binding, **change)

    def test_renamed_overlap_leader_is_not_a_scope_change(self):
        scope = dict(id="id", interval="t", revision="rev", state="active", fingerprint="fp",
                     group="scope/EX-2", paths=["lib/source"], criteria={"retry": "Retry once"})
        failure = dict(self.failure, issue="EX-1")

        def check(**changes):
            return policy.repair_scope(dict(scope, **changes), failure, self.posted, self.claim,
                                       active_state="active", previous=binding)

        binding = None
        binding, _ = check(hold="dependency")
        self.assertEqual(check(group="scope/EX-1"), (binding, False))
        for group in (None, "fixed-group", "scope/", "scope/invalid/group"):
            with self.assertRaises(ValueError):
                check(group=group)
        with self.assertRaises(ValueError):
            check(group="scope/EX-1", hold="overlap")

    def test_missing_regression_requires_a_reviewed_pair_and_independent_test_inventory(self):
        posted = dict(self.posted, base="b"*40)
        receipt = dict(issue="EX-1", base=posted["base"], head=posted["head"], tree="c"*40)
        source, test = "lib/retry.py", "tests/test_retry.py"
        review = dict(self.context, head=posted["head"], base=posted["base"], tree=receipt["tree"],
                      verified=True, paths=[source, test], finding="audit-2", companion_test=test,
                      criteria="Verify that a successful retry never repeats the write.")
        approved = {source, test, "lib/other.py"}
        options = dict(repository="org/repo", stage="next", interval="t", approved_paths=approved)

        def plan(finding=review, changed=source+"\0", **kwargs):
            def git(*args):
                return {"merge-base": posted["base"], "rev-parse": receipt["tree"],
                        "diff": changed}[args[0]]
            return policy.review_repair(posted, receipt, finding, git=git, **{**options, **kwargs})

        self.assertIsNone(plan())
        tests = {test}
        repair = plan(approved_test_paths=tests)
        self.assertEqual(repair["review"], review)
        current = dict(self.context, current_review=review)
        claimed = policy.claim_repair(posted, repair, self.claim, **current)
        self.assertEqual(claimed["repair_count"], 1)
        self.assertIsNone(policy.claim_repair(posted, repair, claimed, **current))
        for wrong in (set(), {"lib/other.py"}, {source, test}, test, None):
            self.assertIsNone(plan(approved_test_paths=wrong))
        self.assertIsNone(plan(approved_test_paths=tests, approved_paths={source}))
        for changed in ("", source, "lib/other.py\0", f"{source}\0{test}\0", f"{source}\0outside\0"):
            self.assertIsNone(plan(approved_test_paths=tests, changed=changed))
        ordinary = review.copy()
        del ordinary["companion_test"]
        for stale in (ordinary, dict(review, companion_test=None), dict(review, companion_test=source),
                      dict(review, paths=[test]), dict(review, paths=[test, source]),
                      dict(review, paths=[source, test, "lib/other.py"]), dict(review, interval="t2")):
            self.assertIsNone(plan(stale, approved_test_paths=tests))
            self.assertIsNone(policy.claim_repair(posted, repair, self.claim, **self.context,
                                                  current_review=stale))
        # With a test in the submitted diff the ordinary policy still applies.
        self.assertIsNotNone(plan(ordinary, changed=f"{source}\0{test}\0"))

    def test_exact_failed_step_and_unique_owner(self):
        members = [self.member, dict(issue="EX-2", head="f"*40, paths=["docs/page"])]
        gate = dict(self.job, id=35, name="gate")
        result = self.resolve(gate, self.job, members=members)
        self.assertEqual((result["job_id"], result["issue"], result["step"]), (44, "EX-1", "compile"))
        self.assertIsNone(self.resolve(gate))
        self.assertIsNone(self.resolve(self.job, dict(gate, name="unrecognized")))
        self.assertIsNone(self.resolve(self.job, dict(self.job, id=45)))
        self.assertIsNone(self.resolve(self.job, members=members[1:]))
        self.assertIsNone(self.resolve(self.job, members=[self.member, dict(members[1], paths=["lib/another"])]))
        self.assertIsNone(self.resolve(self.job, members=[self.member, dict(members[1], paths=[])]))

    def test_suite_and_aggregation_gate_cannot_be_interchanged(self):
        step = "test"
        suite = dict(self.job, name="checks / unit", steps=[dict(name=step, conclusion="failure")])
        gate = dict(self.job, name="checks / all", id=45,
                    steps=[dict(name="aggregate", conclusion="failure")])
        rules = {(suite["name"], step): (["lib/"], "Restore unit behavior and rerun the suite.")}
        owner = dict(self.member, paths=["lib/source", "docs/readme"], approved_paths=["lib/source"])

        def select(*jobs, member=owner):
            return policy.identify_repair(
                self.failure, dict(total_count=len(jobs), jobs=list(jobs)), [member], rules,
                {(gate["name"], "aggregate")}, require_summary=True)

        task = select(gate, suite)
        self.assertEqual((task["job"], task["step"], task["job_id"]), (suite["name"], step, 44))
        self.assertEqual(task["paths"], ["lib/source"])
        self.assertIsNone(select(suite))
        self.assertIsNone(select(gate))
        self.assertIsNone(select(gate, dict(suite, name=gate["name"])))
        self.assertIsNone(select(gate, dict(suite, name="checks / renamed")))
        self.assertIsNone(select(gate, suite, dict(gate, id=46)))
        self.assertIsNone(select(gate, suite, member=dict(owner, approved_paths=["lib/elsewhere"])))
        self.assertIsNone(select(gate, dict(suite, steps=suite["steps"] + gate["steps"])))

    def test_malformed_attempt_is_held_without_losing_other_jobs(self):
        for changes in (dict(steps=None), dict(steps=[None]), dict(name=[]),
                        dict(run_attempt=2.0), dict(run_id=30.0),
                        dict(steps=self.job["steps"] + [dict(conclusion="cancelled")])):
            self.assertIsNone(self.resolve(dict(self.job, **changes)))
        for paths in (["lib/../secret"], "lib/source", [5], ["lib/source", "lib/source"]):
            self.assertIsNone(self.resolve(self.job, members=[dict(self.member, paths=paths)]))
        self.assertIsNone(self.resolve(self.job, members=[self.member, None]))
        self.assertIsNone(self.resolve(self.job, members=[
            self.member, dict(self.member, issue="EX-2", paths=["docs/test"])]))

    def test_changes_requested_after_ci_are_bound_to_one_quarantined_revision(self):
        source = self.posted["head"]
        review = dict(source=source, ids=[42], paths=["lib/source", "docs/notes"],
                      confirmed_paths=["lib/source"], requires_owner=False, digest="a"*64)
        task = dict(self.failure, kind="changes_requested", issue="EX-1", tracker_id="id",
                    member=self.member["head"], interval="t", lineage_verified=True,
                    source=source, review=review, criteria="Verify the independent regression.")

        def claim(value, current):
            return policy.claim_repair(self.posted, value, self.claim,
                                       current_review=current, **self.context)

        self.assertEqual(policy.failure_action(task, 0), "repair")
        self.assertNotIn("job_id", task)
        self.assertEqual(claim(task, review)["repair_count"], 1)
        self.assertIsNone(claim(task, None))
        self.assertIsNone(claim(task, dict(review, ids=[43])))
        self.assertIsNone(claim(task, dict(review, digest="b"*64)))
        for change in (dict(ids=[]), dict(ids=[42, 42]), dict(ids=[True]), dict(source="c"*40),
                       dict(digest=None), dict(digest="a"*63), dict(digest="Z"*64),
                       dict(confirmed_paths=["lib/elsewhere"]), dict(confirmed_paths=[]),
                       dict(paths=["lib/../secret"]), dict(requires_owner=True), dict(body="raw comment")):
            observed = dict(review, **change)
            invalid = dict(task, review=observed)
            self.assertEqual(policy.failure_action(invalid, 0), "unverified")
            self.assertIsNone(claim(invalid, observed))
        for change in (dict(lineage_verified=False), dict(attempt=False), dict(criteria=""),
                       dict(candidate=dict(self.failure["candidate"], head="b"*40))):
            self.assertIsNone(claim(dict(task, **change), review))
        with tempfile.TemporaryDirectory() as directory:
            sent = []
            dispatch = lambda action, item: sent.append(item["review"]["ids"])
            self.assertEqual(policy.act_once(directory, task, 0, dispatch), "repair")
            updated = dict(task, review=dict(review, ids=[43]))
            self.assertEqual(policy.act_once(directory, updated, 0, dispatch), "reconcile")
            self.assertEqual(sent, [[42]])

    def test_incomplete_untrusted_or_wrong_attempt(self):
        self.assertIsNone(self.resolve(self.job, total=2))
        self.assertIsNone(self.resolve(self.job, self.job))
        for changed in [dict(run_attempt=1), dict(run_id=2), dict(head_sha="d"*40), dict(id=True),
                        dict(steps=[]), dict(status="in_progress"), dict(conclusion="cancelled")]:
            self.assertIsNone(self.resolve(dict(self.job, **changed)))
        for changed in [dict(verified=False), dict(stage="different"), dict(head="d"*40),
                        dict(kind="transient"), dict(repository="other")]:
            self.assertIsNone(self.resolve(self.job, failure=dict(self.failure, **changed)))

    def test_only_the_current_submission_can_be_reopened_once(self):
        repair = dict(self.resolve(self.job), source=self.posted["head"], tracker_id="id",
                      interval="t", lineage_verified=True)
        self.assertIsNone(policy.submission_hold(self.posted, repair, self.claim, **self.context))
        claimed = policy.claim_repair(self.posted, repair, self.claim, **self.context)
        self.assertEqual(claimed["repair_count"], 1)
        self.assertIsNone(policy.claim_repair(self.posted, repair, claimed, **self.context))
        self.assertIsNone(policy.claim_repair(self.posted, dict(repair, run_id=31), claimed, **self.context))
        for changed in [dict(verified=False), dict(issue="EX-2"), dict(tracker_id="other"),
                        dict(interval="old"), dict(lineage_verified=False), dict(source="f"*40),
                        dict(job_id=0), dict(criteria=" "), dict(member="invalid")]:
            self.assertIsNone(policy.claim_repair(self.posted, dict(repair, **changed), self.claim, **self.context))
        for changed in [dict(head="f"*40), dict(state="review"), dict(id="other")]:
            self.assertIsNone(policy.claim_repair(dict(self.posted, **changed), repair, self.claim, **self.context))
        self.assertIsNone(policy.claim_repair(self.posted, repair, dict(self.claim, repair_count=2), **self.context))
        stale = dict(self.claim, progress_started_at="old")
        self.assertIsNone(policy.claim_repair(self.posted, repair, stale, **self.context))
        self.assertEqual(policy.submission_hold(self.posted, None, self.claim, **self.context), "submitted")
        self.assertTrue(policy.submission_hold(None, repair, self.claim, **self.context))
        self.assertIsNone(policy.submission_hold(None, None, self.claim, **self.context))

    def test_one_resolution_for_exact_claim_and_prompt(self):
        task = dict(self.resolve(self.job), source=self.posted["head"], tracker_id="id",
                    interval="t", lineage_verified=True)
        claim = policy.claim_repair(self.posted, task, self.claim, **self.context)
        workflow = policy.digest("reviewed prompt")
        decision = dict(issue="EX-1", id="id", blocker_id="stop", claim=policy.digest(claim),
                        request=policy.digest(task), workflow=workflow)

        def check(record=decision, current=claim, order=task, submission=self.posted):
            return policy.resolved_blocker(submission, order, current, record, workflow, **self.context)

        self.assertEqual(check(), "stop")
        self.assertIsNone(check(dict(decision, workflow=policy.digest("other"))))
        self.assertIsNone(check(current=dict(claim, continued_after="stop")))
        self.assertIsNone(check(order=dict(task, criteria="changed")))
        self.assertIsNone(check(submission=dict(self.posted, head="0"*40)))
        self.assertIsNone(check(dict(decision, claim=policy.digest(self.claim)), current=self.claim))

    def test_conflicts_before_publication_are_bound_to_a_moving_target(self):
        with tempfile.TemporaryDirectory() as directory:
            def command(*args):
                return subprocess.run(
                    ["git", "-c", "user.name=Example", "-c", "user.email=test@example.invalid",
                     "-c", "core.hooksPath=/dev/null", *args], cwd=directory,
                    capture_output=True, text=True,
                    env=dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1"))

            def git(*args):
                result = command(*args)
                result.check_returncode()
                return result.stdout.strip()

            def probe(*args):
                result = command(*args)
                return result.returncode, result.stdout

            def change(text):
                Path(directory, "shared file").write_text(text)
                git("add", "shared file")
                git("commit", "-qm", text)
                return git("rev-parse", "HEAD")

            git("init", "-q")
            base = change("original")
            source = change("implementation")
            git("checkout", "-q", "--detach", base)
            target = change("integration")
            posted = dict(self.posted, head=source, base=base)
            receipt = dict(issue="EX-1", head=source, tree=git("rev-parse", source + "^{tree}"), base=base)
            options = dict(repository="org/repo", stage="next", interval="t", criteria="Resolve and test",
                           git=git, probe=probe, approved_paths={"shared file"})

            def plan(**changes):
                return policy.conflict_repair(posted, receipt, target, **{**options, **changes})

            conflict = plan()
            self.assertEqual(conflict["conflicts"], ["shared file"])
            self.assertNotIn("run_id", conflict)
            self.assertIsNone(plan(approved_paths={"different"}))
            self.assertIsNone(policy.conflict_repair(posted, dict(receipt, tree="0"*40), target, **options))
            for status, raw in [(0, "a"*40 + "\0"), (128, "error"), (1, "broken"),
                                (1, "a"*40 + "\0../path\0"), (1, "a"*40 + "\0shared file")]:
                self.assertIsNone(plan(probe=lambda *args: (status, raw)))
            self.assertIsNone(policy.claim_repair(posted, conflict, self.claim, **self.context))
            options = dict(self.context, current_base=target)
            first = policy.claim_repair(posted, conflict, self.claim, **options)
            self.assertEqual(first["repair_claim"], source)
            self.assertIsNone(policy.claim_repair(posted, conflict, first, **options))
            self.assertIsNone(policy.claim_repair(dict(posted, base="a"*40), conflict, self.claim, **options))
            self.assertIsNone(policy.claim_repair(posted, dict(conflict, target_base="b"*40), self.claim, **options))
            self.assertEqual(policy.failure_action(dict(conflict, verified=False), 0), "unverified")
            calls = []
            self.assertEqual(policy.act_once(Path(directory)/"log", conflict, 0, lambda a, v: calls.append(a)), "repair")
            self.assertEqual(policy.act_once(Path(directory)/"log", dict(conflict, target_base="c"*40),
                                             0, lambda a, v: calls.append(a)), "reconcile")
            self.assertEqual(calls, ["repair"])

    def test_refresh_requires_recorded_parents_and_exact_trees(self):
        with tempfile.TemporaryDirectory() as directory:
            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=Example", "-c", "user.email=test@example.invalid",
                     "-c", "core.hooksPath=/dev/null", *args], cwd=directory, text=True,
                    env=dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
                ).strip()

            def change(name):
                Path(directory, name).write_text(name)
                git("add", name)
                git("commit", "-qm", name)
                return git("rev-parse", "HEAD")

            git("init", "-q")
            base = change("base")
            source = change("source")
            git("checkout", "-q", "--detach", base)
            records = {}

            def record(commit, parent):
                records[commit] = dict(head=commit, base=parent, issue="EX-1",
                                       tree=git("rev-parse", commit + "^{tree}"))

            def verify(exclude=lambda _: False):
                return policy.verified_refresh("EX-1", latest, member, source, git, records.get, exclude)

            record(source, base)
            member, latest = source, base
            self.assertTrue(verify())
            for name in ("first", "second"):
                latest = change(name)
                tree = git("merge-tree", "--write-tree", latest, member)
                member = git("commit-tree", tree, "-p", latest, "-p", member, "-m", name)
                record(member, latest)
                self.assertTrue(verify())
            self.assertFalse(verify(lambda rev: rev == member))
            self.assertFalse(verify(lambda rev: rev == source))
            records[source]["issue"] = "EX-2"
            self.assertFalse(verify())
            record(source, base)
            # A plausible looking receipt cannot bless an altered merge tree.
            member = git("commit-tree", records[source]["tree"], "-p", latest, "-p", source, "-m", "wrong")
            record(member, latest)
            self.assertFalse(verify())
            records.pop(member)
            self.assertFalse(verify())
