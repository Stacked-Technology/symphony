"""One opt-in tick inside an existing protected release coordinator.

The trusted adapter owns provider reads, step reservations, credentials and
all write gates. No timer, publisher or alternate admission path lives here.
"""

from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import stat
import tempfile

_HERE = Path(__file__).resolve().parent
_POLICY = runpy.run_path(str(_HERE / "queue_policy.py"))
_RETRY = runpy.run_path(str(_HERE / "release_recovery.py"))["read_retry"]
_SHA = re.compile("[0-9a-f]{40}")
_REF = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._-]*(?:/[A-Za-z0-9_][A-Za-z0-9._-]*)*")
_FIELDS = ("main", "integration", "tree", "count", "contains_main")


def _positive(n):
    return type(n) is int and n > 0


def _minute(value):
    if not isinstance(value, str) or not re.fullmatch(r"(?:[01]\d|2[0-3]):[0-5]\d", value):
        raise ValueError("invalid UTC window")
    return int(value[:2]) * 60 + int(value[3:])


def in_window(config, now):
    """Check only scheduling eligibility. Recheck every gate before a write."""
    if not isinstance(config, dict) or config.get("enabled") is not True:
        return False
    refs = [config.get(k) for k in ("source", "target")]
    if (not _positive(now) or not _positive(config.get("interval_seconds"))
            or not isinstance(config.get("repository"), str)
            or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", config["repository"])
            or refs[0] == refs[1] or any(not isinstance(r, str) or not _REF.fullmatch(r)
                                         or ".." in r or r.endswith((".", ".lock")) for r in refs)):
        return False
    if "window" not in config:
        return True
    try:
        window = config["window"]
        start, end = _minute(window["start"]), _minute(window["end"])
        utc = datetime.fromtimestamp(now, timezone.utc)
    except (TypeError, KeyError, ValueError, OverflowError, OSError):
        return False
    minute = utc.hour * 60 + utc.minute
    return start <= minute < end if start <= end else minute >= start or minute < end


def _check(info, directory=False):
    expect = stat.S_ISDIR if directory else stat.S_ISREG
    if not expect(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError("unsafe scheduling store")


def _read(path, scope):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return {"scope": scope, "at": 0, "due": 0, "current": None}
    with os.fdopen(fd, "rb") as f:
        _check(os.fstat(fd))
        record = json.loads(f.read(65537))
    if record["scope"] != scope or record["at"] < 0 or record["due"] < 0:
        raise ValueError("invalid scheduling record")
    return record


def _write(path, record):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as f:
        tmp = Path(f.name)
        try:
            json.dump(record, f, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
            os.replace(tmp, path)
            fd = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            tmp.unlink(missing_ok=True)


def _identity(scope, source, snap):
    return _POLICY["digest"]([scope, source, snap["main"], snap["integration"], snap["tree"]])


def _snapshot(config, raw):
    if (not isinstance(raw, dict) or any(k in raw and raw[k] != config[k]
                                         for k in ("repository", "source", "target"))
            or not all(isinstance(raw.get(k), str) and _SHA.fullmatch(raw[k])
                       for k in ("main", "integration", "tree"))
            or type(raw.get("count")) is not int or raw["count"] < 0
            or type(raw.get("contains_main")) is not bool):
        raise ValueError("incomplete snapshot")
    # Carry exclusion flags across status-cache reuse, without storing paths.
    return {**{k: raw[k] for k in _FIELDS},
            "conflict": bool(raw.get("conflict")), "excluded_changes": bool(raw.get("excluded_changes"))}


def _merge(observation, snap, current):
    merge = observation.get("merge")
    if (not isinstance(merge, str) or not _SHA.fullmatch(merge)
            or merge in (snap["main"], snap["integration"])
            or current.get("merge", merge) != merge
            or observation.get("parents") != [snap["main"], snap["integration"]]
            or observation.get("tree") != snap["tree"]):
        raise ValueError("merge identity mismatch")
    return merge


def _retired(config, current, seen):
    """A fresh, authenticated closed-PR observation must clear every effect."""
    snap = current["snapshot"]
    return (not current.get("merge") and not seen.get("merge")
            and seen.get("verified") is True and seen.get("closed") is True
            and seen.get("merged") is False and seen.get("occupied") is False
            and seen.get("pending") is False
            and all(seen.get(k) == config[k] for k in ("repository", "source", "target"))
            and seen.get("base") == snap["main"] and seen.get("head") == snap["integration"]
            and seen.get("tree") == snap["tree"])


def _agent(directory, key, payload, callback):
    """Share one advisory slot across targets without waiting for capacity."""
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(directory / "assistant.lock", flags, 0o600), "r+") as lock:
        _check(os.fstat(lock.fileno()))
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return "busy", None
        if not _POLICY["reserve"](directory, key, payload):
            return "reserved", None
        return "finished", callback(payload)


def _assist(directory, config, key, snap, reviewed, assist):
    data = {k: config[k] for k in ("repository", "source", "target")}
    data.update(head=snap["integration"], base=snap["main"], tree=snap["tree"],
                count=snap["count"], reviewed=reviewed)
    try:
        state, ref = _agent(directory, ["checklist", key], data, assist)
    except Exception:
        return {"state": "unavailable"}
    if state != "finished":
        return {"state": state}
    if not isinstance(ref, str) or not re.fullmatch("[0-9a-f]{64}", ref):
        return {"state": "unavailable"}
    return {"state": "assessed", "receipt": ref}


def _triage(directory, config, current, failure, handoff):
    """At most one non-authoritative investigation for this exact release."""
    if (not callable(handoff) or not isinstance(failure, dict)
            or failure.get("kind") not in ("validation", "delivery")
            or not _positive(current.get("pr")) or not _positive(failure.get("run_id"))
            or not _positive(failure.get("attempt"))
            or (failure["kind"] == "delivery") != bool(current.get("merge"))):
        return None
    snap = current["snapshot"]
    data = {k: config[k] for k in ("repository", "source", "target")}
    data.update(head=snap["integration"], base=snap["main"], tree=snap["tree"], pr=current["pr"],
                kind=failure["kind"], run_id=failure["run_id"], attempt=failure["attempt"])
    if current.get("merge"):
        data["merge"] = current["merge"]
    if any(k in failure and failure[k] != v for k, v in data.items()):
        return None
    return _agent(directory, ["triage", current["key"]], data, handoff)[1]


def tick(config, directory, *, now, capture, advance, observe, handoff=None, decision=None, assist=None):
    """Run at most one protected coordinator step. All callbacks are trusted.

    See RELEASE_SCHEDULE.md for callback contracts and the durable store.
    """
    if not isinstance(config, dict) or config.get("enabled") is not True:
        return {"action": "disabled"}
    if not in_window({k: v for k, v in config.items() if k != "window"}, now):
        return {"action": "invalid configuration"}
    scope = [config["repository"].casefold(), config["target"]]
    name = _POLICY["digest"](scope)
    directory = Path(directory)
    directory.mkdir(mode=0o700, exist_ok=True)
    _check(directory.lstat(), directory=True)
    path = directory / (name + ".json")
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(directory / (name + ".lock"), flags, 0o600), "r+") as lock:
        _check(os.fstat(lock.fileno()))
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"action": "occupied"}
        record = _read(path, scope)
        if record["at"] >= now:
            return {"action": "duplicate" if record["at"] == now else "clock drift"}
        if record.get("errors", 0) >= 3:
            return {"action": "observation unavailable", **record.get("blocked", {})}
        if record.get("retry_at", 0) > now:
            return {"action": "backoff", "next_due": record["retry_at"]}
        active = record["current"]
        allowed = in_window(config, now)
        if not active and not allowed:
            return {"action": "outside window"}
        if not active and now < record["due"]:
            return {"action": "not due", "next_due": record["due"]}
        record["at"] = now
        snap = active["snapshot"] if active else None
        number = active.get("pr") if active else None

        def finish(action, *, decision_id=None, run=None, failed=False):
            # A closed window can observe a pending PR, but cannot reconcile
            # an uncertain publication or advance. Keep its retry budget.
            if not failed and action != "outside window":
                record.pop("errors", None)
                record.pop("retry_at", None)
            result = {"action": action}
            if action != "outside window":
                result["next_due"] = record.get("retry_at", record["due"])
            if snap:
                result["snapshot"] = snap
                checklist = record.get("assistant")
                if checklist and checklist["key"] == _identity(scope, config["source"], snap):
                    result["assistant"] = checklist["status"]
            if number:
                result["pr"] = number
            if active and active.get("merge"):
                result["merge"] = active["merge"]
            if _positive(run):
                result["run"] = run
            if decision_id:
                result["decision"] = decision_id
            if failed and record.get("errors", 0) >= 3:
                result.pop("next_due", None)
                record["blocked"] = result
            _write(path, record)
            return result

        def hold(reason, ref=None, *, failed=False):
            # Persist ownership, cadence and any exhausted budget before a
            # notification can time out or interrupt the coordinator.
            result = finish(reason, decision_id=ref, failed=failed)
            if not ref and decision and snap:
                try:
                    ref = decision(dict(snap), reason, number)
                except Exception:
                    result["decision_unavailable"] = True
                if ref:
                    result["decision"] = ref
                if failed:
                    record["blocked"] = result
                    _write(path, record)
            return result

        def failed_step():
            record["errors"] = record.get("errors", 0) + 1
            retry = _RETRY(record["errors"], now)
            record["retry_at"] = retry or now + config["interval_seconds"]
            if retry:
                return finish("backoff", failed=True)
            return hold("observation unavailable", failed=True)

        def triage(reply):
            # A classifier may be interrupted after the first PR or merge
            # observation. Never lose that identity on the following tick.
            _write(path, record)
            try:
                ref = _triage(directory, config, active, reply["failure"], handoff)
            except Exception:
                # A lost handoff reply never restores the dispatch budget.
                ref = None
            if ref:
                active["decision"] = ref
            return hold("unresolved failure", reply.get("decision") or active.get("decision"))

        retiring = False
        if active:
            if (active["source"] != config["source"] or active["key"] != _identity(scope, active["source"], snap)
                    or (number is not None and not _positive(number))):
                return hold("verification mismatch")
            if number:
                try:
                    seen = observe(dict(snap), number)
                except Exception:
                    return failed_step()
                if (not isinstance(seen, dict) or not _positive(seen.get("pr")) or seen["pr"] != number):
                    return hold("verification mismatch")
                if seen.get("owned", True) is not True:
                    return hold("release hold")
                state = seen.get("state")
                if state == "retired":
                    if not _retired(config, active, seen):
                        return hold("verification mismatch")
                    retiring = True
                if state in ("merged", "delivered") or seen.get("merge"):
                    try:
                        active["merge"] = _merge(seen, snap, active)
                    except ValueError:
                        return hold("verification mismatch")
                if state == "failed" and "failure" in seen:
                    return triage(seen)
                if state in ("merged", "delivered"):
                    delivery = seen.get("delivery")
                    if delivery is None and state == "merged":
                        return finish("merged", decision_id=seen.get("decision"))
                    if (not isinstance(delivery, dict) or delivery.get("merge") != active["merge"]
                            or (state == "delivered" and (delivery.get("verified") is not True
                                                       or delivery.get("applicable") is False))
                            or (state == "merged" and delivery.get("applicable") is not False)):
                        return hold("verification mismatch")
                    _POLICY["reserve"](directory, ["completed", active["key"]], {"merge": active["merge"], "pr": number})
                    record["current"] = None
                    return finish(state)
                if state not in ("pending", "retired") or active.get("merge"):
                    return hold("release hold", seen.get("decision"))
            if not allowed:
                return finish("outside window")

        try:
            raw = capture()
            fresh = _snapshot(config, raw)
        except Exception:
            return failed_step()
        key = _identity(scope, config["source"], fresh)
        # Earlier ownership never overrides a negative current observation.
        if raw.get("owned", True) is not True:
            return hold("release hold") if active else finish("occupied")
        if retiring:
            if raw.get("held") is not False or raw.get("occupied"):
                return hold("release hold")
            if (fresh["integration"], fresh["main"]) == (snap["integration"], snap["main"]):
                return hold("stale")
            _POLICY["reserve"](directory, ["retired", active["key"]],
                               {"pr": number, "snapshot": snap, "replacement": key})
            record["current"] = None
            return finish("retired")
        if active and (active["key"] != key or raw.get("already_released") is True
                       or not fresh["count"] or fresh["main"] == fresh["integration"]):
            return hold("stale")
        snap = fresh
        if not active:
            record["due"] = now + config["interval_seconds"]
            if not snap["count"] or snap["main"] == snap["integration"]:
                return finish("no changes")
            if (directory / (_POLICY["digest"](["retired", key]) + ".json")).exists():
                return hold("retired")
            marker = directory / (_POLICY["digest"](["completed", key]) + ".json")
            if raw.get("already_released") is True or marker.exists():
                return finish("already released")
        if raw.get("held") is not False:
            return hold("release hold")
        view = dict(raw)
        if view.get("pr") is not None:
            pr = view["pr"]
            if (not isinstance(pr, dict) or not _positive(pr.get("number", number))
                    or (number and pr.get("number", number) != number)
                    or pr.get("head") != snap["integration"] or pr.get("base") != snap["main"]):
                return hold("stale")
            if not number and raw.get("owned") is not True:
                return finish("occupied")
        elif number:
            view["pr"] = {"head": snap["integration"], "base": snap["main"]}
        action = _POLICY["release_action"](view)
        if (not active and not view.get("pr") and not raw.get("occupied")
                and config.get("release_assistant") is True and callable(assist)
                and snap["contains_main"] and not snap["conflict"] and not snap["excluded_changes"]
                and type(raw.get("reviewed")) is bool):
            prior = record.get("assistant", {})
            if prior.get("key") != key or prior["status"]["state"] == "busy":
                status = _assist(directory, config, key, snap, raw["reviewed"], assist)
                record["assistant"] = {"key": key, "status": status}
        if action in ("owner_review", "refresh_or_review", "stale"):
            return hold(action)
        if raw.get("occupied"):
            return finish("occupied")
        if active and not number:
            action = "reconcile"
        if not active:
            active = dict(key=key, source=config["source"], snapshot=snap)
            record["current"] = active
        if not number and view.get("pr"):
            # An interrupted merge may move the target before the next
            # capture. Observe the exact owned PR first on restart.
            number = active["pr"] = view["pr"]["number"]
        # A crash here leaves an obligation to reconcile the same snapshot.
        # The publisher separately reserves every distinct provider operation.
        _write(path, record)
        try:
            reply = advance(dict(raw, idempotency_key=key), action)
        except Exception:
            return failed_step()
        if not isinstance(reply, dict) or not isinstance(reply.get("action"), str):
            return hold("verification mismatch")
        action = reply["action"]
        if action in ("merged", "delivered"):
            return hold("verification mismatch")
        if action in ("occupied", "stale") or reply.get("owned") is False:
            if not number and reply.get("clear") is True:
                record["current"] = None
            return finish(action, decision_id=reply.get("decision"))
        if "pr" in reply:
            if not _positive(reply["pr"]) or (number and number != reply["pr"]):
                return hold("verification mismatch")
            number = active["pr"] = reply["pr"]
        if reply.get("failure") and number:
            return triage(reply)
        return finish(action, decision_id=reply.get("decision"), run=reply.get("run"))
