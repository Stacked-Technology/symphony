"""Prepare one local two-parent refresh. The coordinator owns publication and all gates.

Use a dedicated, private directory per pair. A pre-existing work/ is evidence
of an earlier attempt: verify it or reconcile it, never remove or reset it.
The mirror contributes objects only. No checkout, config, hook or ref in it
is used to compute the candidate.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess

_CONFIG = b"[core]\n\tbare = false\n\tfilemode = true\n\thooksPath = /dev/null\n\tfsmonitor = false\n"
_SHA = re.compile(r"[0-9a-f]{40}")


def _check(condition):
    if not condition:
        raise ValueError("invalid refresh state")


def _private(path):
    path = Path(path)
    info = path.lstat()
    _check(path.is_absolute() and stat.S_ISDIR(info.st_mode)
           and info.st_uid == os.getuid() and not info.st_mode & 0o077)
    return path.resolve(strict=True)


def _objects(mirror):
    mirror = Path(mirror)
    _check(mirror.is_absolute())
    mirror = mirror.resolve(strict=True)
    dot = mirror / ".git"
    if dot.is_file():  # Linked worktree: read the two pointers, never its config.
        prefix, sep, target = dot.read_text().rstrip("\n").partition(": ")
        _check(prefix == "gitdir" and sep and target)
        dot = mirror / target
    elif not dot.is_dir():
        dot = mirror
    if (dot / "commondir").is_file():
        dot /= (dot / "commondir").read_text().rstrip("\n")
    objects = (dot / "objects").resolve(strict=True)
    _check(objects.is_dir())
    return objects


def _git(work, *args, extra=None, data=None, conflict=False):
    # Never inherit a repository locator, hook, credential helper, filter,
    # object substitution, tracing destination or user template.
    env = dict(PATH=os.defpath, HOME=os.devnull, LC_ALL="C", GIT_CONFIG_NOSYSTEM="1",
               GIT_CONFIG_GLOBAL=os.devnull, GIT_ATTR_NOSYSTEM="1", GIT_ALLOW_PROTOCOL="",
               GIT_TERMINAL_PROMPT="0", GIT_NO_LAZY_FETCH="1", GIT_NO_REPLACE_OBJECTS="1",
               GIT_OPTIONAL_LOCKS="0", GIT_DIR=str(work / ".git"), GIT_WORK_TREE=str(work))
    command = ["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", *args]
    result = subprocess.run(command, cwd=work, env={**env, **(extra or {})}, input=data or b"",
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=120)
    _check(result.returncode == 0 or (conflict and result.returncode == 1))
    return (result.returncode, result.stdout) if conflict else result.stdout


def _merge(work, base, source):
    status, raw = _git(work, "merge-tree", "--write-tree", "--name-only", "--no-messages",
                       "-z", base, source, conflict=True)
    _check(raw.endswith(b"\0"))
    tree, *paths = os.fsdecode(raw[:-1]).split("\0")
    _check(_SHA.fullmatch(tree) and bool(paths) == bool(status))
    _check(all(not {"", ".", ".."}.intersection(p.split("/")) for p in paths))
    return tree, paths


def _commits(*oids):
    _check(all(type(s) is str and _SHA.fullmatch(s) and s != "0" * 40 for s in oids))


def _copy_pair(work, objects, base, source):
    # Borrow objects only during import. Copy the two reachable histories,
    # without any other refs, shallow boundaries, or persistent alternates.
    borrowed = {"GIT_ALTERNATE_OBJECT_DIRECTORIES": json.dumps(str(objects), ensure_ascii=False)}
    for oid in (base, source):
        _check(_git(work, "cat-file", "-t", oid, extra=borrowed) == b"commit\n")
    _git(work, "pack-objects", "--revs", "--quiet", "--threads=1", "--window=0",
         "--delta-base-offset", ".git/objects/pack/pack", data=f"{base}\n{source}\n".encode(), extra=borrowed)
    return _git(work, "merge-base", base, source).strip() == source.encode()


def prepare(directory, mirror, base, source, *, now, name, email):
    """Return ready, conflict or current. On errors preserve all partial work."""
    _commits(base, source)
    _check(type(now) is int and 0 < now < 2**63)
    _check(type(name) is str and name and name.isprintable() and name.strip(" .,;:\t") == name
           and "<" not in name and ">" not in name)
    _check(type(email) is str and email.isprintable() and re.fullmatch(r"[^@\s<>]+@[^@\s<>]+", email))
    root = _private(directory)
    objects = _objects(mirror)
    _check(not root.is_relative_to(Path(mirror).resolve()) and not root.is_relative_to(objects.parent))
    work = root / "work"
    work.mkdir(mode=0o700)
    _git(work, "init", "-q", "--template=", "--object-format=sha1")
    (work / ".git/config").write_bytes(_CONFIG)
    current = _copy_pair(work, objects, base, source)
    if current:
        _git(work, "checkout", "-q", "--detach", base)
        return {"state": "current"}
    tree, paths = _merge(work, base, source)
    if paths:
        _git(work, "checkout", "-q", "--detach", base)
        return {"state": "conflict", "paths": paths}
    identity = {f"GIT_{who}_{key}": value for who in ("AUTHOR", "COMMITTER")
                for key, value in (("NAME", name), ("EMAIL", email), ("DATE", f"@{now} +0000"))}
    head = _git(work, "commit-tree", tree, "-p", base, "-p", source, extra=identity,
                data=b"Refresh integration from the protected source\n").decode().strip()
    _commits(head)
    _git(work, "checkout", "-q", "--detach", head)
    _check(verify(root, base, source, head, tree))
    return {"state": "ready", "head": head, "tree": tree}


def _checkout(directory):
    work = _private(_private(directory) / "work")
    dot = work / ".git"
    _check(all(stat.S_ISDIR(p.lstat().st_mode) for p in (dot, dot / "objects", dot / "objects/pack")))
    _check(all(stat.S_ISREG((dot / item).lstat().st_mode) for item in ("config", "HEAD", "index")))
    _check(not any(os.path.lexists(dot / item) for item in (
        "commondir", "config.worktree", "shallow", "objects/info/alternates", "info/attributes",
        "info/grafts", "index.lock", "HEAD.lock", "MERGE_HEAD")))
    _check((dot / "config").read_bytes() == _CONFIG)
    return work


def recover(directory, base, source):
    """Read back an interrupted local result. Never repair or reset a checkout."""
    _commits(base, source)
    work = _checkout(directory)
    head = (work / ".git/HEAD").read_text().strip()
    _commits(head)
    tree, paths = _merge(work, base, source)
    # A returning pair can have a detached resolution and a saved inventory.
    # Recover only the hold. The coordinator must recheck both approvals.
    if paths and (head == base or os.path.lexists(work.parent / "conflicts.json")):
        return {"state": "conflict", "paths": paths}
    _check(verify(directory, base, source, head, tree))
    return {"state": "ready", "head": head, "tree": tree}


def verify(directory, base, source, head, tree, *, conflicts=None):
    """Authenticate the detached candidate against independently recorded IDs."""
    try:
        _commits(base, source, head, tree)
        work = _checkout(directory)
        _check((work / ".git/HEAD").read_bytes() == head.encode() + b"\n")
        raw = _git(work, "cat-file", "commit", head)
        _check(hashlib.sha1(f"commit {len(raw)}\0".encode() + raw).hexdigest() == head)
        _check(raw.startswith(f"tree {tree}\nparent {base}\nparent {source}\nauthor ".encode()))
        _check(_git(work, "merge-base", base, source).strip() != source.encode())
        automatic, paths = _merge(work, base, source)
        if conflicts is None:
            _check(not paths and tree == automatic)
        else:
            # Compare only. Never use Git's unresolved tree as a candidate.
            _check(paths and paths == conflicts)
            changed = _git(work, "diff-tree", "--no-commit-id", "--no-renames", "-r",
                           "--name-only", "-z", automatic, tree)
            _check(changed.endswith(b"\0") and
                   sorted(changed[:-1].split(b"\0")) == sorted(map(os.fsencode, paths)))
            # A change of mode or marker labels alone does not resolve text.
            _git(work, "-c", "core.whitespace=-blank-at-eol,-blank-at-eof,-space-before-tab",
                 "diff-tree", "--check", "--no-renames", "-r", base, tree)
        _check(all(line.startswith(b"H ") for line in _git(work, "ls-files", "-v", "-z").split(b"\0") if line))
        return not _git(work, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching")
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        return False
