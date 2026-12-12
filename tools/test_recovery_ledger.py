import unittest

from queue_policy import failure_action
from recovery_ledger import pending_reviews, requested_changes, retry_plan, review_digest, startup_failures


HEAD = "a"*40
BASE = "b"*40


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.run = dict(attempt=2, run_id=72, mode="selected")
        self.job = dict(id=4, run_id=72, run_attempt=2, head_sha=HEAD, status="completed", name="tests",
                        conclusion="failure", steps=[dict(name="initialize", conclusion="failure")])
        self.aggregate = dict(self.job, id=6, name="summary",
                              steps=[dict(name="validate selected jobs", conclusion="failure")])
        self.identity = dict(number=39, head=HEAD, base=BASE)
        self.failure = dict(**self.run, **self.identity, finished=100, stage="next",
                            repository="org/repo", kind="transient", verified=True)
        self.owner = dict(**self.run, request=self.identity)

    def classify(self, *jobs, total=None):
        doc = dict(jobs=list(jobs), total_count=len(jobs) if total is None else total)
        return startup_failures(doc, 72, 2, HEAD, allowed={"tests", "summary"}, setup_steps={"initialize"},
                                summaries={("summary", "validate selected jobs")})

    def test_setup_and_summary(self):
        self.assertEqual(self.classify(self.job, self.aggregate), (4,))
        self.assertEqual(self.classify(dict(self.job, conclusion="startup_failure", steps=[])), (4,))
        self.assertEqual(self.classify(dict(self.job, conclusion="timed_out")), (4,))
        self.assertEqual(self.classify(self.aggregate), ())
        self.assertEqual(self.classify(dict(self.job, name="summary", steps=self.job["steps"])), (4,))

    def test_mixed_or_unverified_work_is_not_retried(self):
        for delta in (dict(run_id=74), dict(run_attempt=3), dict(status="queued"), dict(head_sha=BASE),
                      dict(name="other lane"), dict(steps=[]), dict(conclusion="cancelled"),
                      dict(steps=[dict(name="unit", conclusion="failure")]),
                      dict(steps=self.job["steps"]+[dict(name="compile", conclusion="failure")])):
            with self.subTest(delta=delta):
                self.assertEqual(self.classify(self.job, dict(self.job, id=7, **delta)), ())
        self.assertEqual(self.classify(self.job, total=2), ())
        self.assertEqual(self.classify(self.job, self.job), ())

    def plan(self, owner, now, **updates):
        return retry_plan(owner, dict(self.failure, **updates), now, failure_action, first_attempt=2)

    def test_backoff_and_lost_response(self):
        self.assertEqual(self.plan(self.owner, 159), ("backoff", None))
        action, journal = self.plan(self.owner, 160)
        self.assertEqual((action, journal["attempt"], journal["infra_retries"]), ("retry", 3, 1))
        self.assertEqual(self.plan(journal, 400), ("reconcile", None))
        self.assertEqual(self.plan(journal, 399, attempt=3), ("backoff", None))
        action, journal = self.plan(journal, 400, attempt=3)
        self.assertEqual((action, journal["attempt"], journal["infra_retries"]), ("retry", 4, 2))
        self.assertEqual(self.plan(journal, 999, attempt=4), ("exhausted", None))
        journal.pop("infra_retries")
        self.assertEqual(self.plan(journal, 999, attempt=4), ("exhausted", None))

    def test_drift_and_invalid_evidence(self):
        for change in (dict(head=BASE), dict(base=HEAD), dict(mode="other"), dict(number=40), dict(run_id=99),
                       dict(kind="code"), dict(verified=False), dict(finished=float("nan")), dict(finished=10**400)):
            self.assertEqual(self.plan(self.owner, 999, **change), ("unverified", None))
        self.assertEqual(self.plan(dict(self.owner, infra_retries=False), 999), ("unverified", None))


class ReviewTest(unittest.TestCase):
    def setUp(self):
        self.review = dict(id=3, user={"id": 8}, commit_id=HEAD, state="CHANGES_REQUESTED",
                           body="untrusted", submitted_at="2025-08-01T10:01:00Z")
        self.line = dict(id=14, pull_request_review_id=3, user={"id": 8}, path="lib/one", line=5,
                         side="RIGHT", commit_id=HEAD, body="untrusted")

    def examine(self, reviews, comments):
        return requested_changes(reviews, comments, HEAD, ["lib/one"], lambda r: r["user"]["id"] == 8)

    def test_exact_scope_without_source_text(self):
        self.assertEqual(self.examine([self.review], [self.line]), dict(
            ids=[3], paths=["lib/one"], confirmed_paths=["lib/one"], requires_owner=False,
            digest=review_digest([self.review], [self.line])))
        for delta in (dict(path="lib/two"), dict(line=None), dict(side="LEFT"), dict(commit_id=BASE),
                      dict(user=dict(id=12)), dict(pull_request_review_id=88)):
            self.assertTrue(self.examine([self.review], [dict(self.line, **delta)])["requires_owner"])
        self.assertTrue(self.examine([self.review], [])["requires_owner"])
        self.assertTrue(self.examine([dict(self.review, commit_id=BASE)], [self.line])["requires_owner"])

    def test_malformed_identity_or_scope(self):
        row = dict(self.review, id=1)
        note = dict(self.line, pull_request_review_id=True)
        self.assertTrue(self.examine([row], [note])["requires_owner"])
        with self.assertRaises(ValueError):
            requested_changes([self.review], [self.line], HEAD, ["lib/one\n"], lambda r: True)
        self.assertTrue(requested_changes(
            [self.review], [self.line], HEAD, ["lib/one"], lambda r: "unknown")["requires_owner"])

    def test_only_current_requests_and_no_other_reviewer_clearance(self):
        for final in ("APPROVED", "DISMISSED"):
            resolved = dict(self.review, state=final, id=2, submitted_at="2025-08-01T10:02:00Z")
            self.assertIsNone(self.examine([resolved, self.review], [self.line]))
            self.assertTrue(self.examine(
                [resolved, self.review, dict(self.review, user={"id": 9}, id=6)], [self.line])["requires_owner"])
        with self.assertRaises(ValueError):
            self.examine([self.review, self.review], [])
        with self.assertRaises(ValueError):
            self.examine([dict(self.review, user=None)], [])

    def test_review_submission_order_and_ambiguity(self):
        approval = dict(self.review, id=17, state="APPROVED", submitted_at="2025-08-01T10:00:00Z")
        self.assertEqual(pending_reviews([self.review, approval]), [self.review])
        self.assertEqual(pending_reviews([approval, self.review]), [self.review])
        for stamp in ("2025-08-01T06:01:00-04:00", "2025-08-01T10:01:00", "invalid", None):
            with self.assertRaises(ValueError):
                pending_reviews([self.review, dict(approval, submitted_at=stamp)])
        draft = dict(approval, state="PENDING", submitted_at=None)
        self.assertEqual(pending_reviews([self.review, draft]), [self.review])

    def test_review_digest_binds_edits_and_positions(self):
        original = self.examine([self.review], [self.line])
        self.assertNotIn("untrusted", str(original))
        self.assertRegex(original["digest"], "^[0-9a-f]{64}$")
        for change in (dict(id=88), dict(path="other"), dict(body="amended"), dict(line=6), dict(start_line=2)):
            self.assertNotEqual(original["digest"], self.examine([self.review], [dict(self.line, **change)])["digest"])
        self.assertNotEqual(original["digest"], self.examine([dict(self.review, body="amended")], [self.line])["digest"])
        with self.assertRaises(ValueError):
            self.examine([self.review], [self.line, self.line])
        second = dict(self.line, id=8)
        self.assertEqual(review_digest([self.review], [self.line, second]), review_digest([self.review], [second, self.line]))
