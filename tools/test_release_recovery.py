import unittest

from release_recovery import approved_snapshot, read_retry, step_plan


class ReleaseRecovery(unittest.TestCase):
    def setUp(self):
        self.identity = "d" * 64
        self.review = dict(repository="org/project", owner="release-owner", base="a" * 40,
                           head="b" * 40, tree="c" * 40, release_authorized=True,
                           approved_pr=12, focused_evidence="verified scope")
        self.args = [self.review[k] for k in ("repository", "owner", "base", "head", "tree")]

    def test_scope_owner_and_hold(self):
        self.assertTrue(approved_snapshot(self.review, *self.args, held=False))
        self.assertTrue(approved_snapshot(self.review, *self.args, held=False, number=12))
        for held in (True, None, 0):
            self.assertFalse(approved_snapshot(self.review, *self.args, held=held))
        for change in (dict(repository="other/repo"), dict(owner="other"), dict(base="d" * 40),
                       dict(head="e" * 40), dict(tree="f" * 40), dict(hold=True), dict(revoked=True),
                       dict(release_authorized=1), dict(focused_evidence=" "), dict(approved_pr=13)):
            with self.subTest(change=change):
                self.assertFalse(approved_snapshot(dict(self.review, **change), *self.args, held=False, number=12))

    def plan(self, prior=None, observation="absent", now=100):
        return step_plan(self.identity, prior, observation, now)

    def test_lost_reply_reconciles_without_replay(self):
        action, first = self.plan()
        self.assertEqual(action, "reserve")
        self.assertEqual(self.plan(first, now=999), ("reconcile", None))
        self.assertEqual(self.plan(first, now=1000), ("hold", None))
        action, confirmed = self.plan(first, "present", 1100)
        self.assertEqual((action, confirmed["state"]), ("observed", "confirmed"))
        self.assertEqual(self.plan(confirmed, now=1200), ("hold", None))
        self.assertEqual(self.plan(confirmed, "present", 1200), ("observed", confirmed))

    def test_only_positive_unsent_can_retry(self):
        _, first = self.plan()
        unsent = dict(first, state="unsent")
        self.assertEqual(self.plan(unsent, now=159), ("backoff", None))
        action, second = self.plan(unsent, now=160)
        self.assertEqual((action, second["attempt"]), ("reserve", 2))
        self.assertEqual(self.plan(second, now=460), ("reconcile", None))
        self.assertEqual(self.plan(dict(second, state="unsent"), now=459), ("backoff", None))
        action, third = self.plan(dict(second, state="unsent"), now=460)
        self.assertEqual((action, third["attempt"]), ("reserve", 3))
        self.assertEqual(self.plan(dict(third, state="unsent"), now=850), ("exhausted", None))
        self.assertEqual(self.plan(dict(third, state="unsent"), "present", 850)[0], "observed")

    def test_drift_corruption_or_partial_observation(self):
        _, first = self.plan()
        for observation in ("unknown", "conflict", "present", None):
            self.assertEqual(self.plan(observation=observation), ("hold", None))
        for change in (dict(at=-1), dict(at=101), dict(attempt=0), dict(attempt=False),
                       dict(identity="c" * 64), dict(state="timeout"), dict(state=None)):
            self.assertEqual(self.plan(dict(first, **change)), ("hold", None))

    def test_read_budget(self):
        self.assertEqual([read_retry(i, 100) for i in (1, 2, 3, True)], [160, 400, None, None])
