"""Prepare one reverse merge inside the trusted release poll, never a release.

The worker has no provider API. Only the protected integration coordinator
can take an independently reviewed request. See INTEGRATION_REFRESH.md.
"""

import fcntl
import json
import os
from pathlib import Path
import runpy

_HERE = Path(__file__).resolve().parent
_schedule = runpy.run_path(str(_HERE / "release_schedule.py"))
_worker = runpy.run_path(str(_HERE / "refresh_worker.py"))
_policy = _schedule["_POLICY"]
_check, _write = _schedule["_check"], _schedule["_write"]


def _private(path):
    path.mkdir(mode=0o700, exist_ok=True)
    _check(path.lstat(), directory=True)
    return path


def _exact(receipt, request):
    return isinstance(receipt, dict) and all(
        k in receipt and type(receipt[k]) is type(v) and receipt[k] == v for k, v in request.items()
    )


def _verified(receipt, request, snap):
    return (_exact(receipt, request) and receipt.get("verified") is True
            and receipt.get("reviewed") is True and receipt.get("checks") is True
            and _schedule["_positive"](receipt.get("pr"))
            and receipt.get("parents") == [request["base"], request["head"]]
            and isinstance(receipt.get("merge"), str) and _schedule["_SHA"].fullmatch(receipt["merge"])
            and receipt["merge"] not in (request["head"], request["base"], request["source"])
            and (snap["main"] != request["source"] or snap["contains_main"])
            and (snap["tree"] == request["tree"] if snap["integration"] == receipt["merge"]
                 else receipt.get("verified_descendant") == snap["integration"]))


def _inventory(work):
    fd = os.open(work / "conflicts.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        _check(os.fstat(f.fileno()))
        return json.load(f)


def tick(config, directory, *, now, capture, owner, mirror, name, email,
         review=None, enqueue=None, landing=None, resolution=None):
    """Call under the release lease. Never wait for a worker, CI or approval."""
    if (not isinstance(config, dict) or config.get("enabled") is not True
            or config.get("integration_refresh") is not True):
        return {"action": "disabled"}
    if not _schedule["in_window"](config, now):
        return {"action": "outside window or invalid configuration"}

    directory = _private(Path(directory).absolute())
    # Serialize per integration target, even when two sources are configured.
    scope = [config["repository"].casefold(), config["source"]]
    root = _private(_private(directory / "refresh") / _policy["digest"](scope))
    path = root / "state.json"
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(root / "lock", flags, 0o600), "r+") as lock:
        _check(os.fstat(lock.fileno()))
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"action": "occupied"}
        record = _schedule["_read"](path, scope)
        if record["at"] >= now or record["due"] > now or record.get("errors", 0) >= 3:
            return record["result"]
        record.update(at=now, due=0)

        def finish(action, **details):
            record["result"] = dict(action=action, **details)
            if action not in ("backoff", "observation unavailable"):
                record.pop("errors", None)
            _write(path, record)
            return record["result"]

        def sample():
            return _schedule["_snapshot"](config, capture())

        def available(snap):
            # Include pending manual work, not just published PRs. Incomplete
            # reads raise. An empty string or False is not an explicit clear.
            other = owner(dict(snap))
            if other is not None:
                return finish("occupied", owner=other if isinstance(other, str) else "unknown")
            if sample() != snap:
                return finish("stale")

        def advance():
            snap = sample()
            identity = dict(repository=scope[0], target=scope[1], upstream=config["target"],
                            base=snap["integration"], source=snap["main"])
            key = _policy["digest"](identity)
            current = record["current"]
            if current and (current["key"] != key or current.get("submitted")):
                request = current.get("request")
                seen = landing(dict(request), dict(snap)) if request and landing else None
                if seen is not None:
                    if (_exact(seen, request) and seen.get("pending") is True
                            and current["key"] == key and _schedule["_positive"](seen.get("pr"))):
                        return finish("awaiting protected integration", request=request, pr=seen["pr"])
                    if not _verified(seen, request, snap) or sample() != snap:
                        return finish("verification mismatch", request=request)
                    record["current"] = None
                    return finish("integrated", request=request, pr=seen["pr"],
                                  merge=seen["merge"], assessment=snap)
                if current.get("submitted"):
                    return finish("reconcile", request=request)
                # Preserve the old workspace and immutable reservation.
                current = record["current"] = None
            if snap["contains_main"] or identity["base"] == identity["source"]:
                return finish("current")
            work = _private(root / key)
            if not current:
                blocked = available(snap)
                if blocked:
                    return blocked
                payload = dict(identity, key=key, started=now)

                def prepare(job):
                    return _worker["prepare"](work, mirror, job["base"], job["source"],
                                              now=job["started"], name=name, email=email)

                state, result = _schedule["_agent"](directory, ["refresh", key], payload, prepare)
                if state == "busy":
                    return finish("assistant busy")
                if state == "reserved":
                    try:
                        result = _worker["recover"](work, identity["base"], identity["source"])
                    except Exception:
                        return finish("reconcile", key=key, **identity)
                if result["state"] == "conflict":
                    paths = result["paths"]
                    if os.path.lexists(work / "conflicts.json"):
                        if _inventory(work) != paths:
                            return finish("reconcile", key=key, **identity)
                    else:
                        _write(work / "conflicts.json", paths)
                    # Keep even unusually long or non-UTF8 names out of the bounded journal.
                    result = dict(state="conflict", count=len(paths), digest=_policy["digest"](paths),
                                  paths=paths if len(json.dumps(paths)) <= 8192 else [])
                current = record["current"] = dict(key=key, result=result)
                if result["state"] == "ready":
                    current["request"] = dict(identity, key=key, head=result["head"], tree=result["tree"])
                # Save before any provider read or handoff that might fail.
                finish("prepared", key=key)
            if not current.get("checked"):
                blocked = available(snap)
                if blocked:
                    return blocked
                current["checked"] = True

            result = current["result"]
            resolving = result["state"] == "conflict"
            if resolving:
                # The scope owner's resolution is separate from independent PR review.
                claim = dict(identity, key=key, conflict_count=result["count"], conflict_digest=result["digest"])
                approved = resolution(dict(claim)) if resolution else None
                if not _exact(approved, claim) or approved.get("approved") is not True:
                    return finish("conflict", key=key, **result, **identity)
                request = dict(claim, head=approved.get("head"), tree=approved.get("tree"))
            elif result["state"] == "ready":
                request = current["request"]
                if not _exact(request, dict(identity, key=key, head=result["head"], tree=result["tree"])):
                    return finish("verification mismatch")
            else:
                return finish("stale", key=key)

            def verified():
                conflicts = None
                if resolving:
                    try:
                        conflicts = _inventory(work)
                    except (OSError, ValueError):
                        return False
                    if (not isinstance(conflicts, list) or len(conflicts) != result["count"]
                            or _policy["digest"](conflicts) != result["digest"]
                            or result["paths"] not in ([], conflicts)):
                        return False
                return _worker["verify"](work, identity["base"], identity["source"],
                                         request["head"], request["tree"], conflicts=conflicts)

            if resolving and not verified():
                return finish("verification mismatch")
            clearance = review(dict(request)) if review else None
            # A generic approval cannot clear a manual resolution. The trusted
            # adapter owns the repository's path policy and separate approvals.
            if (not _exact(clearance, request) or clearance.get("approved") is not True or not enqueue
                    or (resolving and clearance.get("trusted_inputs_tree") != request["tree"])):
                return finish("review required", request=request)
            if not verified():
                return finish("verification mismatch", request=request)
            blocked = available(snap)
            if blocked:
                return blocked
            # A lost reply means readback only. The existing broker must also
            # check live owner, review, refs, window and gates under its lock.
            current["request"] = request
            current["submitted"] = True
            finish("reconcile", request=request)
            reply = enqueue(dict(request), work / "work")
            if not _exact(reply, request) or reply.get("accepted") is not True:
                return finish("reconcile", request=request)
            return finish("awaiting protected integration", request=request)

        try:
            return advance()
        except Exception:
            errors = record.get("errors", 0) + 1
            record["errors"] = errors
            until = _schedule["_RETRY"](errors, now)
            if until:
                record["due"] = until
                return finish("backoff", next_due=until)
            return finish("observation unavailable")
