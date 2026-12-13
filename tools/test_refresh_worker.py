"""Real local Git fixtures. No network, credentials, hooks or repository state required."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from refresh_worker import prepare, verify


class RefreshWorker(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.mirror = self.root / "object source"
        self.mirror.mkdir()
        self.git("init", "-q", "--template=")
        self.original = self.commit({"shared": "initial\n"})
        self.directory = self.fresh("candidate")
        self.work = self.directory / "work"
        self.identity = dict(now=1735787045, name="Release Bot", email="bot@example.invalid")

    def fresh(self, name):
        directory = self.root / name
        directory.mkdir(mode=0o700)
        return directory

    def git(self, *args, repo=None, data=None):
        command = ["git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture",
                   "-c", "user.email=test@example.invalid", *args]
        return subprocess.check_output(
            command, cwd=repo or self.mirror, timeout=30, text=True, input=data,
            env=dict(PATH=os.defpath, HOME=os.devnull, GIT_CONFIG_GLOBAL=os.devnull,
                     GIT_CONFIG_NOSYSTEM="1", GIT_ALLOW_PROTOCOL="", GIT_TERMINAL_PROMPT="0")
        ).strip()

    def commit(self, files):
        for name, value in files.items():
            (self.mirror / name).write_text(value)
        self.git("add", "--all")
        self.git("commit", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def diverge(self):
        base = self.commit({"local": "integration\n"})
        self.git("checkout", "-q", "--detach", self.original)
        return base, self.commit({"other": "main\n"})

    def prepare(self, base, source, directory=None, mirror=None):
        return prepare(directory or self.directory, mirror or self.mirror, base, source, **self.identity)

    def test_isolated_detached_deterministic_and_survives_mirror_loss(self):
        base, source = self.diverge()
        expected = self.git("merge-tree", "--write-tree", base, source)
        self.git("checkout", "-q", "--detach", self.original)
        unrelated = self.commit({"unrelated": "unrelated branch"})
        sentinel = self.root / "hook-ran"
        hooks = self.fresh("hooks")
        hook = hooks / "post-checkout"
        hook.write_text(f'#!/bin/sh\ntouch "{sentinel}"\n')
        hook.chmod(0o700)
        self.git("config", "core.hooksPath", str(hooks))
        self.git("repack", "-ad")
        before = self.git("status", "--porcelain=v1", "-b")
        with patch.dict(os.environ, {"GIT_DIR": str(self.mirror / ".git"), "GIT_CONFIG_COUNT": "1",
                                     "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": str(hooks),
                                     "GIT_WORK_TREE": str(self.mirror), "GIT_TEMPLATE_DIR": str(hooks)}):
            result = self.prepare(base, source)
        self.assertFalse(sentinel.exists())
        self.assertEqual(self.git("status", "--porcelain=v1", "-b"), before)
        self.assertEqual(result["state"], "ready")
        self.assertEqual(result["tree"], expected)
        head = result["head"]
        self.assertEqual(self.git("remote", repo=self.work), "")
        self.assertEqual(self.git("rev-parse", "--is-shallow-repository", repo=self.work), "false")
        self.assertFalse((self.work / ".git/objects/info/alternates").exists())
        self.assertEqual((self.work / ".git/HEAD").read_text(), head + "\n")
        self.assertEqual(self.git("log", "-1", "--format=%P %at %ct %an %ae", repo=self.work),
                         f"{base} {source} 1735787045 1735787045 Release Bot bot@example.invalid")
        self.assertEqual((self.work / "other").read_text(), "main\n")
        self.assertEqual((self.work / "local").read_text(), "integration\n")
        self.assertNotIn(unrelated, self.git("cat-file", "--batch-all-objects", "--batch-check", repo=self.work))
        self.assertEqual(result, self.prepare(base, source, self.fresh("second")))
        self.mirror.rename(self.root / "moved")
        self.assertTrue(verify(self.directory, base, source, head, expected))
        self.git("fsck", "--no-progress", repo=self.work)

    def test_conflicts_preserve_exact_paths_and_base(self):
        paths = ["space and tab\t", "line\nbreak", "-leading", "café"]
        base = self.commit(dict.fromkeys(paths, "destination"))
        self.git("checkout", "-q", "--detach", self.original)
        source = self.commit(dict.fromkeys(paths, "source"))
        result = self.prepare(base, source)
        self.assertEqual(result["state"], "conflict")
        self.assertCountEqual(result["paths"], paths)
        self.assertEqual(self.git("rev-parse", "HEAD", repo=self.work), base)
        self.assertEqual((self.work / paths[0]).read_text(), "destination")

    def test_ancestry_only_and_already_current(self):
        base = self.commit({"shared": "changed\n"})
        self.git("checkout", "-q", "--detach", self.original)
        self.git("add", "--all")
        self.git("commit", "--allow-empty", "-qm", "distinct history")
        source = self.commit({"shared": "changed\n"})
        result = self.prepare(base, source)
        self.assertEqual(result["tree"], self.git("rev-parse", base + "^{tree}"))
        self.assertTrue(verify(self.directory, base, source, result["head"], result["tree"]))
        self.assertEqual(self.prepare(base, self.original, self.fresh("current")), {"state": "current"})
        self.assertEqual(self.prepare(base, base, self.fresh("same")), {"state": "current"})

    def test_bare_fast_forward_still_creates_two_parents(self):
        source = self.commit({"next": "candidate"})
        base = self.original
        bare = self.root / "fixture.git"
        (self.mirror / ".git").rename(bare)
        self.git("config", "core.bare", "true", repo=bare)
        result = self.prepare(base, source, mirror=bare)
        self.assertEqual(self.git("log", "-1", "--format=%P", repo=self.work), base + " " + source)
        self.assertTrue(verify(self.directory, base, source, result["head"], result["tree"]))

    def test_no_replacement_of_prior_or_interrupted_checkout(self):
        base, source = self.diverge()
        self.work.mkdir(mode=0o700)
        path = self.work / "keep"
        path.write_text("original")
        with self.assertRaises(FileExistsError):
            self.prepare(base, source)
        self.assertEqual(path.read_text(), "original")
        self.assertFalse(verify(self.directory, base, source, source, self.original))

    def test_verify_refuses_drift_and_dirty_state(self):
        base, source = self.diverge()
        result = self.prepare(base, source)
        head, tree = result["head"], result["tree"]
        def valid():
            return verify(self.directory, base, source, head, tree)

        self.assertTrue(valid())
        self.assertFalse(verify(self.directory, source, base, head, tree))
        self.assertFalse(verify(self.directory, base, source, head, source))
        self.assertFalse(verify(self.directory, base, source, base, tree))
        (self.work / "ignored").touch()
        self.assertFalse(valid())
        (self.work / "ignored").unlink()
        self.git("update-index", "--skip-worktree", "shared", repo=self.work)
        (self.work / "shared").write_text("tampered")
        self.assertFalse(valid())
        self.git("update-index", "--no-skip-worktree", "shared", repo=self.work)
        self.assertFalse(valid())
        self.git("add", "shared", repo=self.work)
        self.assertFalse(valid())
        other = self.git("write-tree", repo=self.work)
        fake = self.git("commit-tree", other, "-p", base, "-p", source, repo=self.work, data="wrong tree")
        self.git("checkout", "-q", "--detach", fake, repo=self.work)
        self.assertFalse(verify(self.directory, base, source, fake, other))

    def test_rejects_local_config_and_ref_substitution(self):
        base, source = self.diverge()
        result = self.prepare(base, source)
        head, tree = result["head"], result["tree"]
        config = self.work / ".git/config"
        original = config.read_bytes()
        self.git("config", "core.fsmonitor", "unexpected", repo=self.work)
        self.assertFalse(verify(self.directory, base, source, head, tree))
        config.write_bytes(original)
        self.git("checkout", "-q", "-b", "topic", repo=self.work)
        self.assertFalse(verify(self.directory, base, source, head, tree))
        with self.assertRaises(FileExistsError):
            self.prepare(base, source)
        self.assertEqual(self.git("branch", "--show-current", repo=self.work), "topic")

    def test_linked_mirror_and_unrelated_history(self):
        base, source = self.diverge()
        linked = self.root / "linked"
        self.git("worktree", "add", "-q", "--detach", str(linked), source)
        result = self.prepare(base, source, mirror=linked)
        self.assertTrue(verify(self.directory, base, source, result["head"], result["tree"]))
        unrelated = self.git("commit-tree", result["tree"], data="new root", repo=self.work)
        with self.assertRaises(ValueError):
            self.prepare(base, unrelated, self.fresh("unrelated"), self.work)

    def test_input_and_ownership_limits(self):
        base, source = self.diverge()
        for values in (dict(name="person\ncommitter"), dict(email="bad<>"), dict(now=True)):
            with self.assertRaises(ValueError):
                prepare(self.directory, self.mirror, base, source, **{**self.identity, **values})
        with self.assertRaises(ValueError):
            self.prepare("HEAD", source)
        self.directory.chmod(0o755)
        with self.assertRaises(ValueError):
            self.prepare(base, source)
        self.assertFalse(self.work.exists())
