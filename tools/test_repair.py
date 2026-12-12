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
