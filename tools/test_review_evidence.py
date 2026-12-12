import unittest

from review_evidence import acceptance, assessment_key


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
