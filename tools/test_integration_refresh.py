"""Exercise the coordinator, real worker and durable restart boundary together."""

import runpy
from unittest.mock import patch
import unittest

import integration_refresh as refresh
import test_refresh_worker as git_fixture


class Coordinator(unittest.TestCase):
    def setUp(self):
        repo = self.repo = git_fixture.RefreshWorker()
        self.addCleanup(repo.doCleanups)
        repo.setUp()
        base, main = repo.diverge()
        self.store = repo.root / "store"
        self.cfg = dict(repository="example/project", source="next", target="stable", enabled=True,
                        integration_refresh=True, interval_seconds=900)
        self.snap = dict(main=main, integration=base, tree=repo.git("rev-parse", base + "^{tree}"),
                         count=1, contains_main=False, held=True)
        self.args = dict(mirror=repo.mirror, capture=self.snap.copy, owner=lambda snap: None,
                         name="Release Bot", email="bot@example.invalid")
        self.now = 1735787045
        self.sent = []

    def run_tick(self, **overrides):
        self.now += 1
        return refresh.tick(self.cfg, self.store, now=self.now, **{**self.args, **overrides})

    def approve(self, **overrides):
        return self.run_tick(**{"review": lambda q: dict(q, approved=True),
                                "enqueue": lambda q, work: self.sent.append((q, work)), **overrides})

    def test_disabled_manual_and_already_current(self):
        del self.cfg["integration_refresh"]
        self.assertEqual(self.run_tick()["action"], "disabled")
        self.assertFalse(self.store.exists())
        self.cfg["integration_refresh"] = True
        self.assertEqual(self.approve(owner=lambda s: "PR 2"), {"action": "occupied", "owner": "PR 2"})
        self.assertEqual(self.approve(owner=lambda s: False)["action"], "occupied")
        self.snap["contains_main"] = True
        self.assertEqual(self.run_tick()["action"], "current")
        self.assertFalse(list(self.store.glob("*.json")))

    def test_ancestry_only_under_main_hold_one_worker_across_restart(self):
        self.repo.git("checkout", "-q", "--detach", self.snap["integration"])
        self.snap.update(integration=self.repo.commit({"other": "main\n"}), count=0)
        self.snap["tree"] = self.repo.git("rev-parse", "HEAD^{tree}")
        status = self.run_tick()
        self.assertEqual(status["action"], "review required")
        request = status["request"]
        self.assertEqual(request["tree"], self.snap["tree"])
        fresh = runpy.run_path(refresh.__file__)
        self.assertEqual(fresh["tick"](self.cfg, self.store, now=self.now+1, **self.args), status)
        self.assertEqual(len(list(self.store.glob("*.json"))), 1)
        self.assertEqual(len(list(self.store.glob("refresh/*/*/work"))), 1)
        self.assertFalse(self.sent)

    def test_shared_assistant_and_concurrent_same_target(self):
        self.store.mkdir(mode=0o700)
        _, poll = refresh._schedule["_agent"](self.store, ["checklist", "busy"], {}, lambda p: self.run_tick())
        self.assertEqual(poll["action"], "assistant busy")
        nested = []
        def manual(snap):
            nested.append(self.run_tick())
        self.assertEqual(self.run_tick(owner=manual)["action"], "review required")
        self.assertTrue(nested and all(s == {"action": "occupied"} for s in nested))

    def test_conflict_reports_exact_paths_without_retrying(self):
        self.repo.git("checkout", "-q", "--detach", self.snap["integration"])
        self.snap["integration"] = self.repo.commit({"other": "different"})
        self.snap["tree"] = self.repo.git("rev-parse", "HEAD^{tree}")
        receipt = self.approve()
        self.assertEqual((receipt["action"], receipt["paths"]), ("conflict", ["other"]))
        self.assertEqual(self.approve(), receipt)
        self.assertFalse(self.sent)

        # The scope owner resolves the conflict in the private detached checkout.
        work, = self.store.glob("refresh/*/*/work")
        base, source = self.snap["integration"], self.snap["main"]
        tree = self.snap["tree"]

        def commit(first, second, resolved):
            head = self.repo.git("commit-tree", resolved, "-p", first, "-p", second,
                                 "-m", "owner resolution", repo=work)
            self.repo.git("checkout", "-q", "--detach", head, repo=work)
            return dict(head=head, tree=resolved)

        def resolution(q):
            return dict(q, **candidate, approved=True)

        candidate = commit(source, base, tree)
        self.assertEqual(self.approve(resolution=resolution)["action"], "verification mismatch")
        # Even an approved tree cannot discard the unrelated integration file.
        candidate = commit(base, source, self.repo.git("rev-parse", source + "^{tree}", repo=work))
        self.assertEqual(self.approve(resolution=resolution)["action"], "verification mismatch")
        # Staging a merge with HEAD labels changes the provisional blob but leaves markers.
        self.repo.git("checkout", "-q", "--detach", base, repo=work)
        (work / "other").write_text("<<<<<<< HEAD\ndifferent\n=======\nmain\n>>>>>>> source\n")
        self.repo.git("add", "other", repo=work)
        candidate = commit(base, source, self.repo.git("write-tree", repo=work))
        self.assertEqual(self.run_tick(resolution=resolution)["action"], "verification mismatch")
        candidate = commit(base, source, tree)
        self.assertEqual(self.approve(), receipt)
        inventory = work.parent / "conflicts.json"
        contents = inventory.read_bytes()
        inventory.write_text('["unrelated"]')
        self.assertEqual(self.approve(resolution=resolution)["action"], "verification mismatch")
        inventory.write_bytes(contents)
        for change in (dict(approved=1), dict(source=base), dict(base=source), dict(conflict_digest="f"*64),
                       dict(conflict_count=True), dict(key="a"*64)):
            self.assertEqual(self.approve(resolution=lambda q: dict(resolution(q), **change)), receipt)
        for change in (dict(head=base), dict(tree="f"*40)):
            result = self.run_tick(resolution=lambda q: dict(resolution(q), **change))
            self.assertEqual(result["action"], "verification mismatch")
        self.assertEqual(self.approve(resolution=resolution, review=None)["action"], "review required")
        with patch.dict(self.cfg, target="other"), patch.dict(self.snap, contains_main=True, main=base):
            self.assertEqual(self.run_tick()["action"], "current")
        self.assertEqual(self.approve(), receipt)

        def wrong_tree(q):
            return dict(q, tree="f"*40, approved=True, trusted_inputs_tree=tree)

        def reviewed(q):
            return dict(q, approved=True, trusted_inputs_tree=tree)

        self.assertEqual(self.approve(resolution=resolution, review=wrong_tree)["action"], "review required")
        self.assertEqual(self.approve(resolution=resolution, review=reviewed, owner=lambda s: "manual")["action"], "occupied")
        self.assertFalse(self.sent)

        def accept(q, checkout):
            self.sent.append((q, checkout))
            return dict(q, accepted=True)

        status = self.approve(resolution=resolution, review=reviewed, enqueue=accept)
        self.assertEqual(status["action"], "awaiting protected integration")
        request = status["request"]
        self.assertEqual(self.sent, [(request, work)])
        self.assertEqual(request["conflict_digest"], receipt["digest"])
        self.assertEqual(request["conflict_count"], 1)
        self.assertEqual(self.approve(resolution=resolution)["action"], "reconcile")
        self.assertEqual(len(self.sent), 1)

    def test_workflow_resolution_needs_review_of_exact_trusted_inputs(self):
        workflow = ".github/workflows/ci.yml"
        for ref, runner in (("integration", "first"), ("main", "second")):
            self.repo.git("checkout", "-q", "--detach", self.snap[ref])
            (self.repo.mirror / workflow).parent.mkdir(parents=True, exist_ok=True)
            self.snap[ref] = self.repo.commit({workflow: f"name: {runner}\n"})
        base, source = self.snap["integration"], self.snap["main"]
        self.snap.update(tree=self.repo.git("rev-parse", base + "^{tree}"), excluded_changes=True)
        self.assertEqual(self.run_tick()["paths"], [workflow])
        work, = self.store.glob("refresh/*/*/work")
        (work / workflow).write_text("name: reviewed\n")
        self.repo.git("checkout", source, "--", "other", repo=work)
        self.repo.git("add", workflow, repo=work)
        tree = self.repo.git("write-tree", repo=work)
        head = self.repo.git("commit-tree", tree, "-p", base, "-p", source, "-m", "resolved", repo=work)
        self.repo.git("checkout", "-q", "--detach", head, repo=work)

        def resolution(q):
            return dict(q, head=head, tree=tree, approved=True)

        self.assertEqual(self.approve(resolution=resolution)["action"], "review required")
        for wrong in (self.snap["tree"], True):
            status = self.approve(resolution=resolution,
                                  review=lambda q: dict(q, approved=True, trusted_inputs_tree=wrong))
            self.assertEqual(status["action"], "review required")
        self.assertFalse(self.sent)

    def test_drift_before_dispatch_and_after_review(self):
        for key in ("integration", "main"):
            saved = self.snap[key]
            def drift(snap):
                self.snap[key] = "f" * 40
            self.assertEqual(self.approve(owner=drift)["action"], "stale")
            self.snap[key] = saved
        self.assertFalse(list(self.store.glob("*.json")))
        def changed(q):
            self.snap["main"] = "e" * 40
            return dict(q, approved=True)
        self.assertEqual(self.approve(review=changed)["action"], "stale")
        self.assertFalse(self.sent)

    def test_manual_arrival_and_wrong_review_do_not_admit(self):
        self.run_tick()
        self.assertEqual(self.approve(review=lambda q: dict(q, approved=True, tree="f"*40))["action"],
                         "review required")
        self.assertEqual(self.approve(owner=lambda s: "manual")["action"], "occupied")
        work, = self.store.glob("refresh/*/*/work")
        (work / "untracked").touch()
        self.assertEqual(self.approve()["action"], "verification mismatch")
        self.assertFalse(self.sent)

    def test_lost_handoff_never_replays(self):
        def interrupt(q, work):
            self.sent.append(q)
            raise KeyboardInterrupt
        with self.assertRaises(KeyboardInterrupt):
            self.approve(enqueue=interrupt)
        self.assertEqual(self.approve()["action"], "reconcile")
        seen = lambda q, s: dict(q, pending=True, pr=3)
        self.assertEqual(self.approve(landing=seen)["action"], "awaiting protected integration")
        self.snap["integration"] = "f" * 40
        self.assertEqual(self.approve()["action"], "reconcile")
        self.assertEqual(len(self.sent), 1)

    def test_verified_protected_merge_reassesses_without_releasing(self):
        def submit(q, work):
            self.sent.append((q, work))
            return dict(q, accepted=True)
        self.assertEqual(self.approve(enqueue=submit)["action"], "awaiting protected integration")
        req, work = self.sent[0]
        merge = self.repo.git("commit-tree", req["tree"], "-p", req["base"], "-p", req["head"],
                              "-m", "protected merge", repo=work)
        self.snap.update(contains_main=True, integration=merge, tree=req["tree"])
        proof = dict(req, verified=True, reviewed=True, checks=True, pr=17, merge=merge,
                     parents=self.repo.git("show", "-s", "--format=%P", merge, repo=work).split())
        for wrong in (dict(checks=False), dict(pr=True), dict(reviewed=False), dict(parents=[]),
                      dict(tree="f"*40), dict(merge=req["head"])):
            self.assertEqual(self.approve(landing=lambda q, s: dict(proof, **wrong))["action"],
                             "verification mismatch")
        result = self.approve(landing=lambda q, s: proof)
        self.assertEqual((result["action"], result["pr"], result["assessment"]["integration"]),
                         ("integrated", 17, merge))
        self.assertEqual(self.approve()["action"], "current")
        self.assertEqual(len(self.sent), 1)

    def test_local_crash_recovers_checkout_without_a_second_worker(self):
        prepare = refresh._worker["prepare"]
        def crash(*args, **kw):
            prepare(*args, **kw)
            raise KeyboardInterrupt
        with patch.dict(refresh._worker, prepare=crash):
            with self.assertRaises(KeyboardInterrupt):
                self.run_tick()
            self.assertEqual(self.run_tick()["action"], "review required")
        self.assertEqual(len(list(self.store.glob("*.json"))), 1)

    def test_huge_conflict_and_racing_manual_owner(self):
        responses = iter([None, "other", "other", None])
        paths = ["f" * 500] * 200
        with patch.dict(refresh._worker, prepare=lambda *a, **k: dict(state="conflict", paths=paths)):
            for action in ("occupied", "occupied", "conflict", "conflict"):
                status = self.approve(owner=lambda s: next(responses))
                self.assertEqual(status["action"], action)
        self.assertEqual((status["count"], status["paths"]), (len(paths), []))
        self.assertEqual(len(list(self.store.glob("refresh/*/*/conflicts.json"))), 1)

    def test_newer_integration_needs_authenticated_ancestry(self):
        self.approve()
        req = self.sent[0][0]
        self.snap.update(contains_main=True, integration="e"*40, tree="f"*40)
        proof = dict(req, verified=True, reviewed=True, checks=True, pr=17, merge="a"*40,
                     parents=[req["base"], req["head"]])
        self.assertEqual(self.approve(landing=lambda q,s: proof)["action"], "verification mismatch")
        proof.update(verified_descendant=self.snap["integration"])
        self.assertEqual(self.approve(landing=lambda q,s: proof)["action"], "integrated")

    def test_unknown_provider_backoff_and_exhaustion(self):
        calls = []
        def failed(snap):
            calls.append(snap)
            raise TimeoutError
        for delay in (60, 300):
            due = self.run_tick(owner=failed)["next_due"]
            self.assertEqual(due, self.now+delay)
            self.assertEqual(self.run_tick(owner=failed)["action"], "backoff")
            self.now = due
        for _ in range(3):
            self.assertEqual(self.run_tick(owner=failed)["action"], "observation unavailable")
        self.assertEqual(len(calls), 3)
        self.assertFalse(list(self.store.glob("*.json")))
