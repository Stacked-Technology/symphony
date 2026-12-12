"""Pure recovery policy for one protected release, with no provider access."""

import re

_DELAYS = (60, 300)


def _sha(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value) is not None


def _positive(value):
    return type(value) is int and value > 0


def approved_snapshot(review, repository, owner, base, head, tree, *, held, number=None):
    """Require an affirmative, scoped owner decision and an independently clear hold."""
    return (held is False and isinstance(review, dict)
            and isinstance(repository, str) and bool(repository.strip())
            and isinstance(owner, str) and bool(owner.strip())
            and all(_sha(value) for value in (base, head, tree))
            and all(review.get(k) == v for k, v in (
                ("repository", repository), ("owner", owner), ("base", base), ("head", head), ("tree", tree)))
            and review.get("release_authorized") is True
            and not any(review.get(key) for key in ("hold", "revoked", "expired"))
            and isinstance(review.get("focused_evidence"), str) and bool(review["focused_evidence"].strip())
            and (number is None or (_positive(number) and _positive(review.get("approved_pr"))
                                    and review["approved_pr"] == number)))


def step_plan(identity, record, observation, now):
    """Plan one side effect after a fresh, complete read under an exclusive lock.

    Identity is a digest of the repository, operation, reviewed revisions and
    target. Only a *proven unsent* request has a retry budget. An absent object
    cannot disprove a lost response. A positive readback always wins over a
    prior retry plan. The caller must still enforce every independent gate.
    """
    if (not isinstance(identity, str) or not re.fullmatch("[0-9a-f]{64}", identity)
            or not _positive(now) or observation not in ("present", "absent")):
        return "hold", None
    attempt = 0
    if record is not None:
        if not isinstance(record, dict) or record.get("identity") != identity:
            return "hold", None
        attempt, stamp, state = (record.get(k) for k in ("attempt", "at", "state"))
        if (not _positive(attempt) or attempt > len(_DELAYS) + 1 or not _positive(stamp)
                or stamp > now or state not in ("reserved", "unsent", "confirmed")):
            return "hold", None
        if observation == "present":
            return "observed", dict(record, state="confirmed")
        if state == "confirmed":
            return "hold", None
        if state == "reserved":
            return ("reconcile" if now - stamp < 900 else "hold"), None
        if attempt > len(_DELAYS):
            return "exhausted", None
        if now < stamp + _DELAYS[attempt - 1]:
            return "backoff", None
    elif observation == "present":
        # Observing an object does not confer ownership.
        return "hold", None
    return "reserve", dict(identity=identity, at=now, attempt=attempt + 1, state="reserved")


def read_retry(errors, now):
    """Return the next read deadline, or None after two unsuccessful retries."""
    if not _positive(errors) or not _positive(now) or errors > len(_DELAYS):
        return None
    return now + _DELAYS[errors - 1]
