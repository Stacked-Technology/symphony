"""Operator policy for a single queue. All evidence comes from trusted adapters.

No credentials, subprocesses or network. Callers recheck live sources before
writes, keep mutable observations out of the journal and serialize each poll.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import tempfile


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def rank(item):
    priority = item.get("priority")
    priority = priority if priority in (1, 2, 3, 4) else 5
    fast = priority == 1 and item.get("fast") is True
    return priority, not fast, item.get("created") or "~", item["id"]


def schedule(items, capacity, occupied):
    """Pick only independent work. Occupied includes surviving external leases.

    Items must be classified by an operator, including explicit review of
    unstructured constraints. An unclassified card is never promoted.
    """
    used = set(occupied)
    groups = {i["group"] for i in items if i["id"] in used and i.get("group")}
    available = max(0, capacity - len(used))
    starts, promote, waiting = [], [], {}
    for item in sorted(items, key=lambda row: (row["state"] == "backlog", rank(row))):
        key, state, group = item["id"], item["state"], item.get("group")
        if key in used:
            continue
        if item.get("hold"):
            waiting[key] = item["hold"]
        elif not group or item.get("actionable") is not True or state not in ("backlog", "todo", "resume"):
            waiting[key] = "unclassified"
        elif item.get("dependencies_clear") is not True:
            waiting[key] = "dependency"
        elif group in groups:
            waiting[key] = "overlap"
        elif not available:
            waiting[key] = "capacity"
        else:
            (promote if state == "backlog" else starts).append(key)
            groups.add(group)
            used.add(key)
            available -= 1
    return {"start": starts, "promote": promote, "waiting": waiting, "idle": available}


def independent_batches(entries, limit):
    """Prepare disjoint path sets, leaving blocked revisions out of the lane."""
    if limit < 1:
        raise ValueError("invalid batch size")
    batches = []
    for item in sorted(entries, key=lambda e: (-e["priority"], e["id"])):
        if item.get("hold") or item["dependencies"] or not item["paths"]:
            continue
        paths = set(item["paths"])
        for members, used in batches:
            if len(members) < limit and paths.isdisjoint(used):
                members.append(item)
                used.update(paths)
                break
        else:
            batches.append(([item], paths))
    return [members for members, _ in batches]


def failure_action(failure, now, delays=(60, 300)):
    """Return the next eligible action for an exact authenticated failure."""
    if failure.get("verified") is not True or not all(failure.get(k) for k in
            ("repository", "head", "run_id", "attempt", "stage", "kind")):
        return "unverified"
    kind = failure["kind"]
    if kind == "transient":
        count = failure["retries"]
        if not 0 <= count < len(delays):
            return "exhausted"
        return "retry" if now >= failure["finished"] + delays[count] else "backoff"
    if kind == "code" and failure.get("issue") and failure.get("criteria"):
        return "repair"
    return "approval" if kind == "approval" else "diagnose"


def reserve(directory, key, payload):
    """One durable write intent across restarts. A lost reply requires readback."""
    directory = Path(directory)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_mode & 0o077 or directory.stat().st_uid != os.getuid():
        raise PermissionError("unsafe outbox")
    name = directory / (digest(key) + ".json")
    with tempfile.NamedTemporaryFile(dir=directory) as temp:
        temp.write(json.dumps({"key": key, "payload": payload}, sort_keys=True).encode())
        temp.flush()
        os.fsync(temp.fileno())
        try:
            os.link(temp.name, name)
        except FileExistsError:
            return False
        fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    return True


def act_once(directory, failure, now, dispatch):
    """Do not repeat a repair for the same failed revision on a new run."""
    action = failure_action(failure, now)
    if action not in ("repair", "retry"):
        return action
    key = [action, failure["repository"], failure["stage"], failure["head"]]
    key += [failure["issue"]] if action == "repair" else [failure["run_id"], failure["attempt"]]
    if not reserve(directory, key, failure):
        return "reconcile"
    dispatch(action, failure)
    return action


def eligible_done(issue, review, proof):
    """Check independently attested scope against a verified merge receipt.

    The caller verifies signatures/provenance, repository, current ancestry,
    exact membership, tracker interval and absence of outstanding dependencies.
    Never pass worker-supplied review or release records here.
    """
    if not review or not proof or not issue.get("interval") or not issue.get("id"):
        return False
    if any(not issue.get(k) or issue[k] != review.get(k) for k in ("id", "scope", "interval", "repository")):
        return False
    if not all(proof.get(k) == issue[k] for k in ("id", "repository")):
        return False
    if proof.get("contained") is not True or proof.get("member_verified") is not True:
        return False
    if not all(isinstance(proof.get(k), str) and re.fullmatch("[0-9a-f]{40}", proof[k])
               for k in ("merge", "member")):
        return False
    if review.get("member") != proof["member"] or review.get("target") != proof.get("target") or not review.get("target"):
        return False
    criteria = review.get("criteria")
    if not isinstance(criteria, dict) or not criteria or not all(isinstance(v, str) and v.strip() for v in criteria.values()):
        return False
    required = review.get("requires")
    if required not in ("merge", "production", "live"):
        return False
    if required == "merge":
        return True
    receipt = proof.get("release") or {}
    if (receipt.get("merge") != proof["merge"] or receipt.get("id") != issue["id"]
            or receipt.get("verified") is not True or not receipt.get("applied_scope")
            or receipt["applied_scope"] != review.get("release_scope")):
        return False
    return required == "production" or receipt.get("live_validated") is True


def release_action(snapshot):
    """A main snapshot must include the current protected main, with no scope exception."""
    if snapshot.get("conflict") or snapshot.get("excluded_changes"):
        return "owner_review"
    if snapshot.get("occupied"):
        return "wait"
    if (snapshot.get("contains_main") is not True or snapshot.get("reviewed") is not True
            or not snapshot.get("main") or not snapshot.get("integration")):
        return "refresh_or_review"
    if not snapshot.get("pr"):
        return "publish"
    if snapshot["pr"].get("head") != snapshot["integration"] or snapshot["pr"].get("base") != snapshot["main"]:
        return "stale"
    if snapshot.get("admitted") is not True:
        return "admit"
    if all(snapshot.get(k) is True for k in ("checks", "review_current", "protection", "tested_tree")):
        return "merge"
    return "wait"
