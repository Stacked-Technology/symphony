"""Prepare independent batches for one existing protected delivery loop.

Only local, credential-free work belongs in prepare(). Successful preparation
is never a merge or CI receipt. The owner still runs its normal publication,
admission, checks, review, merge and stale-candidate recovery.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
from subprocess import SubprocessError, TimeoutExpired
import tempfile


def _require(ok):
    if not ok:
        raise ValueError("unverified batch state")


def _oid(value):
    return isinstance(value, str) and re.fullmatch("[a-f0-9]{40}", value) is not None


def _digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _private(path):
    meta = path.lstat()
    _require(path == path.resolve() and meta.st_uid == os.getuid() and not meta.st_mode & 0o077)


@contextmanager
def _lock(path):
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    with os.fdopen(fd, "rb") as handle:
        _private(path)
        _require(stat.S_ISREG(os.fstat(fd).st_mode))
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def _sync(root):
    fd = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _save(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        out.write(json.dumps(value, sort_keys=True).encode())
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, path)
    _sync(path.parent)


def _read(path):
    _private(path)
    _require(path.is_file() and path.stat().st_size < 1024 * 1024)
    return json.loads(path.read_bytes())


def _strings(values):
    return isinstance(values, list) and all(isinstance(i, str) and i.strip() for i in values)


def _footprint(plan):
    _require(isinstance(plan, list) and 1 <= len(plan) <= 32)
    keys, paths = set(), set()
    for item in plan:
        _require(_oid(item["commit"]) and _strings([item["id"]]) and _strings(item["dependencies"])
                 and _strings(item["paths"]) and item["paths"] and _strings(item.get("resources", [])))
        keys.update((("issue", item["id"]), ("commit", item["commit"])))
        keys.update(("resource", label) for label in item.get("resources", []))
        for path in item["paths"]:
            _require(all(part not in ("", ".", "..") for part in path.split("/")))
            paths.add(path)
    return keys, paths


def _parents(paths):
    return {path[:i] for path in paths for i, char in enumerate(path) if char == "/"}


def _prepare(directory, binding, plan, now, prepare):
    key = _digest([binding, plan])
    path = directory / (key + ".json")
    record = _read(path) if path.exists() else {"key": key, "tries": 0}
    _require(record["key"] == key)
    state = record.get("state")
    _require(type(record["tries"]) is int and 0 <= record["tries"] <= 3)
    if state == "passed":
        _require(_oid(record.get("tree")) and record["tries"] > 0)
    if state in ("passed", "failed", "exhausted") or now < record.get("next", 0):
        return record
    # A prepare callback has no external side effects. Count a killed process
    # against the retry budget before entering it, even across restarts.
    count = record["tries"] + 1
    if count > 3:
        return dict(record, state="exhausted")
    receipt = dict(key=key, state="backoff", tries=count, next=now + (60 if count == 1 else 300))
    _save(path, receipt)
    try:
        result = prepare(binding["base"], plan)
        if result is None:
            receipt.update(state="failed")
        else:
            _require(_oid(result["tree"]) and result["base"] == binding["base"]
                     and result["changesets"] == [i["commit"] for i in plan])
            receipt.update(state="passed", tree=result["tree"])
    except (OSError, TimeoutError, TimeoutExpired):
        if count == 3:
            receipt.update(state="exhausted")
    except Exception:
        receipt.update(state="failed")
    _save(path, receipt)
    return receipt


def reserve_unavailable(items, *, base, authorized, paths):
    """Isolate unavailable inputs only with exact trusted, retained evidence.

    A missing bundle gives no publication authority. Use the original approval
    and retained store to re-prove its identity and entire conflict footprint.
    Return reservations for advance, never publishable plans.
    """
    reserved = []
    for item in items:
        _footprint([item])
        _require(_oid(base) and item["base"] == base and _oid(item["tree"]))
        _require(authorized(item) is True)
        _require(sorted(paths(base, item["commit"])) == sorted(item["paths"]))
        reserved.append([dict(item, hold="bundle unavailable")])
    return reserved


def advance(directory, *, repository, target, base, validator, plans, reserved, now,
            prepare, current_base, parallelism=4):
    """Return the first prepared plan in trusted priority order and per-item diagnostics.

    plans and reserved include exact commits, normalized Git paths, unresolved
    dependencies and any shared state keys. Keep every unresolved predecessor
    in the conflict set, including items waiting on another predecessor.
    """
    _require(_oid(base) and _strings([repository, target, validator])
             and type(parallelism) is int and 1 <= parallelism <= 16
             and type(now) is int and now >= 0 and len(plans) <= 128)
    root = Path(directory)
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    _private(root)
    binding = dict(repository=repository, target=target, base=base, validator=validator)
    report = dict(binding=binding, rows=[], selected=[])
    with _lock(root / (_digest([repository, target]) + ".lock")):
        keys, used = set(), set()
        work = []
        for group in reserved:
            additional, paths = _footprint(group)
            keys.update(additional)
            used.update(paths)
        parents = _parents(used)
        for plan in plans:
            additional, paths = _footprint(plan)
            row = dict(issues=[i["id"] for i in plan], commits=[i["commit"] for i in plan])
            ancestors = _parents(paths)
            if any(i.get("hold") or i["dependencies"] for i in plan):
                row["state"] = "held"
            elif additional & keys or paths & used or paths & parents or ancestors & used:
                row["state"] = "overlap"
            else:
                work.append((row, plan))
            keys.update(additional)
            used.update(paths)
            parents.update(ancestors)
            report["rows"].append(row)
        with ThreadPoolExecutor(max_workers=parallelism) as pool:
            futures = [pool.submit(_prepare, root, binding, plan, now, prepare) for _, plan in work]
            for (row, plan), future in zip(work, futures):
                try:
                    row.update(future.result())
                except Exception:
                    row["state"] = "unverified"
                if row["state"] == "passed" and not report["selected"]:
                    report["selected"] = plan
        if work and current_base() != base:
            report.update(stale=True, selected=[])
        return report


def rotate_published(record, waiting, *, prepared, observe, move, can_resume=None):
    """Perform at most one authorized journal move per serialized poll.

    A parked PR is already reserved, so it never appears in fresh preparation.
    Observe only to choose a move. The adapter must recheck the exact PR and
    admission under its lease when calling move_published. If local authority
    can lapse independently of review, supply can_resume and repeat that
    check under the lease. Repair and stale recovery keep their own gates.
    """
    active = record["status"] == "published"
    if active:
        if not (prepared or waiting) or observe(record, parked=False) != "review":
            return record
    elif record["status"] != "ready":
        return record

    if not active or not prepared:
        for target in waiting:
            try:
                action = observe(target, parked=True)
                if action not in ("resume", "stale", "repair"):
                    continue
                if action == "resume" and can_resume is not None and can_resume(target) is not True:
                    continue
                if active:
                    # Park first. On the next poll, inspect the waiting PRs
                    # again before restoring any one to the empty journal.
                    break
                if move(target, park=False, action=action) is True:
                    return target
            except (ValueError, TypeError, KeyError, OSError, SubprocessError):
                continue
        else:
            return record

    if move(record, park=True, action="review") is True:
        return {"status": "ready"}
    return record


def move_published(journals, expected, *, park, authorize):
    """Move a published journal under the same lock as the original claim.

    The caller verifies current ownership, reviewer hold and settled admission.
    Never move an ambiguous publication, pending merge or active runner. A
    restored stale PR must go through the original stale recovery path.
    """
    root = Path(journals)
    _private(root)
    candidate = expected["intent"]["candidate"]
    _require(expected["status"] == "published" and _oid(candidate["head"])
             and _oid(candidate["tree"]) and _oid(candidate["base"])
             and type(park) is bool and expected.get("url"))
    active = root / "active-delivery.json"
    waiting = root / ("waiting-" + candidate["head"] + ".json")
    source, dest = (active, waiting) if park else (waiting, active)
    with _lock(root / "delivery-intent.lock"):
        if os.path.lexists(dest) or _read(source) != expected or authorize(expected) is not True:
            return False
        if os.path.lexists(dest) or _read(source) != expected:
            return False
        os.rename(source, dest)
        _sync(root)
        return True
