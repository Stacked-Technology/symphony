import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from review_evidence import acceptance, assessment_key, batch_member


class ReviewEvidenceTest(unittest.TestCase):
    def setUp(self):
        self.subject = dict(repository="org/repo", target="next", id="issue", scope="v1",
                            interval="start", member="c"*40, base="a"*40, tree="e"*40, minimum="merge")
        self.needs = {"size": "Handle empty input"}
        self.record = dict(criterion="size", path="lib/list.py", quote="if not rows:",
                           test_path="tests/list.py", case="test_no_rows", assertion="assert empty([])",
                           reason="The empty input returns without accessing row zero.")
        self.verdict = dict(challenge=assessment_key(self.subject, self.needs), verdict="accept",
                            requires="merge", findings=[self.record])
        self.evidence = dict(self.subject, receipt="job-1", status="passed")
        self.tests = {("tests/list.py", "test_no_rows"): ["assert empty([])"],
                      ("tests/list.py", "test_sorted"): ["assert sorted(rows)"]}
        self.passed = {("tests/list.py", "test_no_rows"): self.evidence}

    def check(self):
        return acceptance(self.subject, self.needs, self.verdict, code={"lib/list.py": ["if not rows:"]},
                          tests=self.tests,
                          passed=self.passed)

    def test_verified_review_preserves_stricter_gate(self):
        self.verdict["requires"] = "production"
        approved = self.check()
        self.assertEqual(approved["requires"], "production")
        self.assertEqual(set(approved["evidence"]), {"size"})
        self.subject["minimum"] = "live"
        self.verdict["challenge"] = assessment_key(self.subject, self.needs)
        self.assertIsNone(self.check())

    def test_no_completion_on_ambiguous_or_changed_evidence(self):
        for source, keys in ((self.record, ("criterion", "quote", "assertion", "test_path", "case", "path", "reason")),
                             (self.subject, ("interval", "target", "id", "scope", "base", "tree", "member")),
                             (self.evidence, ("tree", "member", "base", "repository", "status", "receipt")),
                             (self.verdict, ("verdict", "challenge", "requires"))):
            for key in keys:
                with self.subTest(key=key):
                    old = source[key]
                    source[key] = ""
                    self.assertIsNone(self.check())
                    source[key] = old
        self.passed.clear()
        self.assertIsNone(self.check())

    def test_missing_or_repeated_criteria(self):
        self.needs["second"] = "Retain order"
        self.verdict["challenge"] = assessment_key(self.subject, self.needs)
        self.assertIsNone(self.check())
        self.verdict["findings"].append(self.record.copy())
        self.assertIsNone(self.check())
        self.assertIsNone(assessment_key(self.subject, {}))

    def test_assertion_must_come_from_the_named_case(self):
        for text in ("def test_no_rows():", "test_no_rows", "assert sorted(rows)", "assert empty"):
            with self.subTest(text=text):
                self.record["assertion"] = text
                self.assertIsNone(self.check())
        self.record["assertion"] = "assert empty([])"
        self.tests[("lib/list.py", "test_sorted")] = ["assert sorted(rows)"]
        self.assertIsNone(self.check())

    def test_direct_and_refreshed_submission_must_bind_each_exact_pass(self):
        legacy = self.verdict["challenge"]
        for base, head in (("a"*40, "c"*40), ("5"*40, "6"*40)):
            source = dict(source_base=base, source_head=head, completion_binding="1"*64)
            self.subject.update(source)
            self.evidence.update(source)
            self.verdict["challenge"] = legacy
            self.assertIsNone(self.check())
            self.verdict["challenge"] = assessment_key(self.subject, self.needs)
            self.assertTrue(self.check())
            for key, value in source.items():
                self.evidence.pop(key)
                self.assertIsNone(self.check())
                self.evidence[key] = "7"*len(value)
                self.assertIsNone(self.check())
                self.evidence[key] = value
                self.subject.pop(key)
                self.assertIsNone(assessment_key(self.subject, self.needs))
                self.subject[key] = value
            self.subject["completion_binding"] = self.evidence["completion_binding"] = "8"*64
            self.assertIsNone(self.check())

    def test_partial_invalid_and_inconsistent_source_are_rejected(self):
        self.evidence["source_base"] = None
        self.assertIsNone(self.check())
        source = dict(source_head="c"*40, source_base="a"*40, completion_binding="1"*64)
        for edits in (dict(source_base="0"*40), dict(source_base="d"*40), dict(source_head="d"*40),
                      dict(source_head="d"*40, source_base="d"*40), dict(source_head=None),
                      dict(source_head="x"*40), dict(completion_binding="1"*63), dict(completion_binding=None)):
            self.assertIsNone(assessment_key({**self.subject, **source, **edits}, self.needs))

    def test_batch_requires_own_paths_and_same_admitted_tree(self):
        fields = dict(batch_head="1"*40, batch_tree="2"*40, batch_merge="3"*40)
        self.subject.update(**fields, batch_paths=["lib/list.py", "tests/list.py"])
        self.evidence.update(fields)
        self.verdict["challenge"] = assessment_key(self.subject, self.needs)
        self.assertTrue(self.check())
        for key in fields:
            saved = self.evidence.pop(key)
            self.assertIsNone(self.check())
            self.evidence[key] = "9"*40
            self.assertIsNone(self.check())
            self.evidence[key] = saved
        for owned in (["lib/list.py"], ["tests/list.py"], ["tests/other.py"]):
            self.subject["batch_paths"] = owned
            self.verdict["challenge"] = assessment_key(self.subject, self.needs)
            self.assertIsNone(self.check())
        self.subject.pop("batch_tree")
        self.assertIsNone(assessment_key(self.subject, self.needs))


class MemberTest(unittest.TestCase):
    def git(self, *args):
        env = dict(PATH=os.environ["PATH"], HOME=str(self.root),
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                   GIT_AUTHOR_NAME="Example", GIT_AUTHOR_EMAIL="example@example.invalid",
                   GIT_COMMITTER_NAME="Example", GIT_COMMITTER_EMAIL="example@example.invalid")
        return subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", *args],
                                       cwd=self.root, text=True, env=env).rstrip("\n")

    def commit(self, tree, *parents):
        args = [flag for parent in parents for flag in ("-p", parent)]
        return self.git("commit-tree", tree, *args, "-m", "Same subject")

    def change(self, base, **files):
        if base:
            self.git("checkout", "-q", "--detach", base)
        for name, data in files.items():
            (self.root / name).write_text(data)
        self.git("add", "--all")
        self.git("commit", "-qm", "Same subject")
        return self.git("rev-parse", "HEAD")

    def combine(self, a, b):
        return self.git("merge-tree", "--write-tree", a, b)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.git("init", "-q")
        self.original = self.change(None, shared_test="before\n" + "line\n"*20 + "end\n")
        self.base = self.change(self.original, stable="new base\n")
        self.first = self.change(self.base, alpha="source A\n", test_alpha="test A\n")
        # The second member is a recorded refresh of an older submission.
        source = self.change(self.original, beta="source B\n", test_beta="test B\n")
        self.second = self.commit(self.combine(self.base, source), self.base, source)
        self.assemble(self.first, self.second)

    def assemble(self, first, second):
        self.arrivals = [dict(issue=issue, head=h, base=self.base, tree=self.git("rev-parse", h+"^{tree}"))
                         for issue, h in [("A", first), ("B", second)]]
        self.wrapper = self.commit(self.arrivals[0]["tree"], self.base, first)
        tree = self.combine(self.wrapper, second)
        head = self.commit(tree, self.wrapper, second)
        self.batch = dict(base=self.base, head=head, tree=tree, changesets=[first, second])
        self.merge = self.commit(tree, self.base, head)

    def check(self, issue="A", **options):
        args = dict(candidate=self.batch, arrivals=self.arrivals, issue=issue, merge=self.merge, git=self.git)
        return batch_member(**{**args, **options})

    def test_own_delta_on_exact_ordered_chain(self):
        for owner, member, paths in [("A", self.first, ["alpha", "test_alpha"]),
                                     ("B", self.second, ["beta", "test_beta"])]:
            result = self.check(owner)
            self.assertEqual(result, dict(base=self.base, member=member, paths=paths, batch_merge=self.merge,
                             batch_head=self.batch["head"], batch_tree=self.batch["tree"],
                             tree=self.git("rev-parse", member + "^{tree}")))
            self.assertNotEqual(result["tree"], result["batch_tree"])

    def test_unique_and_complete_authenticated_ownership(self):
        self.assertIsNone(self.check("unknown"))
        for rows in (self.arrivals[:1], self.arrivals[::-1], [*self.arrivals, self.arrivals[0]],
                     [self.arrivals[0], dict(self.arrivals[1], issue="A")],
                     [self.arrivals[0], dict(self.arrivals[1], base=self.original)],
                     [self.arrivals[0], dict(self.arrivals[1], tree=self.batch["tree"])]):
            self.assertIsNone(self.check(arrivals=rows))
        for changes in (dict(changesets=[self.second, self.first]), dict(changesets=[self.first]*2),
                        dict(head=self.wrapper), dict(tree=self.arrivals[0]["tree"])):
            self.assertIsNone(self.check(candidate=dict(self.batch, **changes)))

    def test_clean_merge_with_shared_test_file_is_still_ambiguous(self):
        first = self.change(self.base, alpha="A", shared_test="first\n"+"line\n"*20+"end\n")
        second = self.change(self.base, beta="B", shared_test="before\n"+"line\n"*20+"last\n")
        self.assemble(first, second)
        self.assertIsNone(self.check("A"))
        self.assertIsNone(self.check("B"))

    def test_rewritten_or_omitted_member_cannot_borrow_the_other_proof(self):
        # Same parents and a consistent-looking final tree, but first's source
        # is no longer the source that reached the aggregate.
        altered = self.change(self.batch["head"], alpha="replacement\n")
        tree = self.git("rev-parse", altered + "^{tree}")
        head = self.commit(tree, self.wrapper, self.second)
        merge = self.commit(tree, self.base, head)
        self.assertIsNone(self.check(candidate=dict(self.batch, head=head, tree=tree), merge=merge))
        self.assertIsNone(self.check(merge=self.commit(tree, self.base, self.batch["head"])))
        self.assertIsNone(self.check(merge=self.commit(self.batch["tree"], self.original, self.batch["head"])))
