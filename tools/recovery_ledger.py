"""Conservative recovery decisions for an operator with an exclusive admission lock.

The adapter authenticates the workflow, revision, lane and attempt before using
these functions. This module has no provider client, credentials or write path.
"""

import hashlib
import json
import math
import re
from datetime import datetime


def _positive(value):
    return type(value) is int and value > 0


def _sha(value):
    return isinstance(value, str) and re.fullmatch(r"[a-f0-9]{40}", value) is not None


def startup_failures(document, run_id, attempt, head, *, allowed, setup_steps, summaries=()):
    """Return failed job IDs only for a complete attempt with startup failures alone.

    A failing aggregate can accompany setup failures. Only the configured exact
    aggregate step is exempt, and it can never justify a retry on its own.
    """
    if not (_positive(run_id) and _positive(attempt) and _sha(head) and isinstance(document, dict)):
        return ()
    jobs = document.get("jobs")
    if (not isinstance(jobs, list) or not _positive(document.get("total_count"))
            or document["total_count"] != len(jobs)):
        return ()
    failed, seen = [], set()
    for job in jobs:
        if (not isinstance(job, dict) or job.get("status") != "completed"
                or not _positive(job.get("id")) or job["id"] in seen
                or not _positive(job.get("run_id")) or job["run_id"] != run_id
                or not _positive(job.get("run_attempt")) or job["run_attempt"] != attempt
                or job.get("head_sha") != head):
            return ()
        seen.add(job["id"])
        result, name = job.get("conclusion"), job.get("name")
        if result == "skipped" and not job.get("runner_id"):
            continue
        if not isinstance(name, str) or name not in allowed:
            return ()
        if result == "success":
            continue
        steps = job.get("steps")
        if result == "startup_failure" and steps in (None, []):
            failed.append(job["id"])
            continue
        if result not in ("failure", "timed_out") or not isinstance(steps, list):
            return ()
        errors = []
        for step in steps:
            if (not isinstance(step, dict) or not isinstance(step.get("name"), str)
                    or step.get("conclusion") not in ("success", "skipped", "failure", "timed_out")):
                return ()
            if step["conclusion"] in ("failure", "timed_out"):
                errors.append(step["name"])
        if len(errors) != 1:
            return ()
        if result == "failure" and (name, errors[0]) in summaries:
            continue
        if errors[0] not in setup_steps:
            return ()
        failed.append(job["id"])
    return tuple(sorted(failed))


def retry_plan(owner, failure, now, policy, *, first_attempt):
    """Return (decision, replacement journal) for the owned admission.

    Persist the replacement durably under the same provider lock *before* a
    rerun. A lagging provider or a lost response must never authorize a replay.
    Count every attempt after admission even if a prior journal lost its count.
    """
    if not isinstance(owner, dict) or not isinstance(failure, dict) or not _positive(first_attempt):
        return "unverified", None
    r = owner.get("request")
    if (not isinstance(r, dict) or failure.get("kind") != "transient" or failure.get("verified") is not True
            or not all(_sha(r.get(key)) and r[key] == failure.get(key) for key in ("base", "head"))
            or not _positive(r.get("number")) or failure.get("number") != r["number"]
            or not _positive(failure.get("number"))
            or not _positive(owner.get("run_id")) or not _positive(failure.get("run_id"))
            or owner["run_id"] != failure["run_id"] or not isinstance(owner.get("mode"), str) or not owner["mode"]
            or owner["mode"] != failure.get("mode") or not _positive(owner.get("attempt"))
            or not _positive(failure.get("attempt")) or owner["attempt"] < first_attempt
            or any(type(value) not in (float, int) or not 0 <= value <= 2**63 or not math.isfinite(value)
                   for value in (now, failure.get("finished")))):
        return "unverified", None
    if owner["attempt"] != failure["attempt"]:
        return "reconcile", None
    count = owner.get("infra_retries", 0)
    if type(count) is not int or count < 0:
        return "unverified", None
    count = max(count, owner["attempt"] - first_attempt)
    action = policy(dict(failure, retries=count), now)
    if action != "retry":
        return action, None
    return action, dict(owner, attempt=owner["attempt"] + 1, infra_retries=count + 1)


def pending_reviews(reviews):
    """Return active requests by submission time. Creation order can differ."""
    if not isinstance(reviews, list):
        raise ValueError("review list unavailable")
    latest, seen, submissions = {}, set(), set()
    for row in reviews:
        if (not isinstance(row, dict) or not _positive(row.get("id"))
                or row["id"] in seen or not isinstance(row.get("user"), dict)
                or not _positive(row["user"].get("id"))):
            raise ValueError("review identity unavailable")
        seen.add(row["id"])
        if row.get("state") in ("PENDING", "COMMENTED"):
            continue
        if row.get("state") not in ("CHANGES_REQUESTED", "APPROVED", "DISMISSED"):
            raise ValueError("unknown review state")
        actor, stamp = row["user"]["id"], row.get("submitted_at")
        if not isinstance(stamp, str) or not re.fullmatch(
                r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|[+-]\d\d:\d\d)", stamp):
            raise ValueError("review submission time unavailable")
        instant = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        if (actor, instant) in submissions:
            raise ValueError("ambiguous review order")
        submissions.add((actor, instant))
        if actor not in latest or instant > latest[actor][0]:
            latest[actor] = (instant, row)
    pending = (row for _, row in latest.values() if row["state"] == "CHANGES_REQUESTED")
    return sorted(pending, key=lambda row: row["id"])


def review_digest(reviews, comments):
    """Bind the current requests and their full comments without storing text."""
    if not isinstance(comments, list):
        raise ValueError("comment list unavailable")
    pending = pending_reviews(reviews)
    requests = [[r["id"], r["user"]["id"], r["submitted_at"], r.get("commit_id"), r["state"], r.get("body")]
                for r in pending]
    ids = {r["id"] for r in pending}
    notes = {}
    for note in comments:
        if not isinstance(note, dict):
            raise ValueError("invalid comment")
        parent = note.get("pull_request_review_id")
        if not _positive(parent) or parent not in ids:
            continue
        ident = note.get("id")
        if not _positive(ident) or ident in notes:
            raise ValueError("comment identity unavailable")
        actor = note.get("user")
        notes[ident] = [ident, parent, actor.get("id") if isinstance(actor, dict) else None,
                        note.get("commit_id"), note.get("path"), note.get("side"), note.get("line"),
                        note.get("start_side"), note.get("start_line"), note.get("body")]
    encoded = json.dumps([requests, sorted(notes.values())], separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(encoded.encode()).hexdigest()


def requested_changes(reviews, comments, head, paths, authorized):
    """Bind unresolved change requests to live line comments on exact changed files.

    Return no review text. A missing path or an ambiguous review requires owner
    attention. This evidence conveys no authority to merge or approve a change.
    """
    if (not _sha(head) or not isinstance(reviews, list) or not isinstance(comments, list)
            or not isinstance(paths, (list, set, tuple)) or not paths
            or not all(isinstance(p, str) and p and not p.startswith("/")
                       and not any(ord(c) < 32 or ord(c) == 127 for c in p) and
                       not any(part in ("", ".", "..") for part in p.split("/")) for p in paths)):
        raise ValueError("invalid review input")
    pending = pending_reviews(reviews)
    if not pending:
        return None
    confirmed = set()
    owner = False
    for review in pending:
        if (review.get("commit_id") != head or authorized(review) is not True
                or not isinstance(review.get("body"), str)):
            owner = True
            continue
        matched = False
        for note in comments:
            if not isinstance(note, dict):
                raise ValueError("invalid comment")
            if note.get("pull_request_review_id") != review["id"]:
                continue
            path = note.get("path")
            if (not _positive(note.get("pull_request_review_id")) or not isinstance(note.get("user"), dict)
                    or not _positive(note["user"].get("id")) or note["user"]["id"] != review["user"]["id"]
                    or note.get("commit_id") != head or not _positive(note.get("line"))
                    or not isinstance(note.get("body"), str) or not note["body"].strip()
                    or note.get("side") != "RIGHT" or not isinstance(path, str) or path not in paths):
                owner = True
                continue
            matched = True
            confirmed.add(path)
        owner |= not matched
    return dict(ids=sorted(r["id"] for r in pending), paths=sorted(set(paths)),
                confirmed_paths=sorted(confirmed), requires_owner=owner, digest=review_digest(pending, comments))
