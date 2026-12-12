"""Append one authenticated, unresolved decision to a versioned owner task."""

import hashlib
import json
import re

_DELAYS = (60, 300)


def digest(value):
    data = json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(data.encode()).hexdigest()


def _positive(n):
    return type(n) is int and n > 0


def _matches(task, target):
    return (isinstance(task, dict) and task.get("lifecycle") == "open" and not task.get("finished")
            and all(task.get(k) == v for k, v in target.items())
            and _positive(task.get("version")) and isinstance(task.get("checkpoint"), str))


def deliver(*, target, decision, candidate, question, current, fetch, append, load, save, now,
            covered=None, limit=2000):
    """Attempt one delivery under the caller's exclusive lock.

    The caller authenticates the exact decision and candidate. Its append
    callback must atomically compare the old version before setting the new
    checkpoint. Load returns None for a new key. Saves must be durable before
    returning. Only send trusted, single-line questions. No task text is saved.
    """
    if (not isinstance(target, dict) or not {"owner", "id"} <= set(target)
            or not all(isinstance(v, str) and v.strip() for v in target.values())
            or not isinstance(decision, str) or not re.fullmatch("[a-f0-9]{64}", decision)
            or not isinstance(candidate, dict) or not candidate or not _positive(now)
            or not isinstance(question, str) or not question.isprintable() or not question.strip()
            or not _positive(limit)):
        raise ValueError("invalid decision")
    key = digest([target, decision, candidate])
    entry = load(key)
    if entry is None:
        entry = {"key": key, "tries": 0}
    else:
        if (not isinstance(entry, dict) or entry.get("key") != key or not _positive(entry.get("tries"))
                or entry["tries"] > 3 or not _positive(entry.get("at")) or now < entry["at"]):
            return "invalid"
        entry = entry.copy()
        state = entry.get("state")
        if (state == "reserved" or "version" in entry or "payload" in entry) and (
                not _positive(entry.get("version")) or not isinstance(entry.get("payload"), str)
                or not re.fullmatch("[a-f0-9]{64}", entry["payload"])):
            return "invalid"
        if state in ("confirmed", "covered", "conflict", "exhausted"):
            return state
        if state not in ("retry", "reserved", "full", "unavailable"):
            return "invalid"
        if entry["tries"] > len(_DELAYS):
            # One final observation after a crash during the last write.
            if state != "reserved":
                return "full" if state == "full" else "exhausted"
        elif now < entry["at"] + _DELAYS[entry["tries"] - 1]:
            return "backoff"

    def record(state, **more):
        entry.update(state=state, **more)
        save(key, entry.copy())
        return state

    def retry(state="retry"):
        return record("exhausted" if entry["tries"] > len(_DELAYS) else state)

    final_read = entry["tries"] > len(_DELAYS)
    entry.update(tries=min(3, entry["tries"] + 1), at=now)
    try:
        task = fetch()
    except Exception:
        return retry("unavailable")
    if not _matches(task, target):
        return retry("unavailable")
    checkpoint, version = task["checkpoint"], task["version"]
    if question in checkpoint.splitlines():
        if "version" in entry and version <= entry["version"]:
            return retry()
        return record("confirmed" if "version" in entry else "covered", observed=version)
    if covered is not None and covered(checkpoint) is True:
        return record("covered", observed=version)
    if final_read:
        return record("exhausted")
    text = checkpoint + ("\n" if checkpoint else "") + question
    if "version" in entry and (version != entry["version"] or digest(text) != entry.get("payload")):
        # A concurrent update could have removed our notice after a lost reply.
        # Never restore it or rewrite someone else's edit without reconciliation.
        return record("conflict")
    if len(text.encode("utf-16-le")) // 2 > limit:
        return record("full")
    try:
        if current() is not True:
            return "stale"
    except Exception:
        return retry("unavailable")
    record("reserved", version=version, payload=digest(text))
    try:
        append(task, text)
    except Exception:
        pass  # CAS may already have committed. Read back even on lost replies.
    try:
        observed = fetch()
    except Exception:
        return retry()
    if _matches(observed, target) and observed["version"] > version:
        if question in observed["checkpoint"].splitlines():
            return record("confirmed", observed=observed["version"])
        return record("conflict")
    return retry()


def workflow_owner(*, candidate, verify, question, **delivery):
    """Explicit one-off request. Authenticate the exact blocked attempt again before CAS."""
    if (not isinstance(candidate, dict) or not all(_positive(candidate.get(k)) for k in
            ("number", "run_id", "attempt", "job_id"))
            or not all(isinstance(candidate.get(k), str) and re.fullmatch("[0-9a-f]{40}", candidate[k])
                       for k in ("head", "base"))
            or candidate["head"] == candidate["base"]
            or not all(isinstance(candidate.get(k), str) and candidate[k].strip()
                       for k in ("target", "repository", "workflow"))):
        raise ValueError("incomplete workflow admission")
    identity = digest(["workflow owner", candidate, question])
    return deliver(decision=identity, candidate=candidate, question=question,
                   current=lambda: verify(candidate) is True, **delivery)
