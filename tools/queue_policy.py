"""Operator policy for a single queue. All evidence comes from trusted adapters.

No credentials, subprocesses or network. Callers recheck live sources before
writes, keep mutable observations out of the journal and serialize each poll.
"""

from collections import Counter
from copy import deepcopy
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
    fast = item.get("fast") is True
    return priority, not fast, item.get("created") or "~", item["id"]


def implementation_count(slots, *, pinned):
    """Narrow an adapter's claim, process, lease and fresh edit evidence.

    Count only unambiguous work on the pinned runtime. A second observation
    invalidates both rows, even if only one row has evidence of activity.
    """
    def aliases(row):
        return {key.strip() for key in (row.get("issue"), row.get("task"))
                if isinstance(key, str) and key.strip()}

    issues = Counter(key for row in slots for key in aliases(row))
    workers = Counter(row["worker_pid"] for row in slots if _positive(row.get("worker_pid")))
    count = 0
    for row in slots:
        key, pid = row.get("issue"), row.get("worker_pid")
        row["active_implementation"] = (
            pinned is True and row.get("active_implementation") is True
            and isinstance(key, str) and aliases(row) == {key} and issues[key] == 1
            and _positive(pid) and workers[pid] == 1
        )
        count += row["active_implementation"]
    return count


def wait_details(*sources, excluded=()):
    """Preserve ordered, distinct operator reasons without inflating totals."""
    skip, details = set(excluded), {}
    for source in sources:
        for key, reason in source.items():
            if key not in skip and reason and reason not in details.setdefault(key, []):
                details[key].append(reason)
    return details


def _reservations(item):
    # A named scope and individual path/resource tokens are separate domains.
    tokens = {("resource", value.casefold()) for value in item.get("resources", ())}
    if item.get("group"):
        tokens.add(("group", item["group"]))
    return tokens


def schedule(items, capacity, occupied, *, retrying=()):
    """Select against leases, retry reservations and higher-ranked picks.

    Supply direct resource tokens per item. An unselected bridge must not
    connect unrelated candidates. A retry owns its scope but no worker slot.
    """
    used, deferred = set(occupied), set(retrying)
    reserved = set()
    for item in items:
        if item["id"] in used or item["id"] in deferred or item.get("reserve_scope") is True:
            reserved.update(_reservations(item))
    available = max(0, capacity - len(used))
    starts, promote, waiting = [], [], {}
    # Honor a higher-ranked Todo's direct conflicts while its coordinator
    # snapshot catches up. It limits promotions, never independent starts.
    unseen = 0
    for item in sorted(items, key=lambda row: (row["state"] == "backlog", rank(row))):
        key, state = item["id"], item["state"]
        if key in used:
            continue
        if key in deferred:
            waiting[key] = "retry backoff"
        elif item.get("hold"):
            waiting[key] = item["hold"]
        elif item.get("reserve_scope") is True:
            waiting[key] = "reserved scope"
        elif not item.get("group") or item.get("actionable") is not True or state not in ("backlog", "todo", "resume"):
            waiting[key] = "unclassified"
        elif item.get("dependencies_clear") is not True:
            waiting[key] = "dependency"
        elif not reserved.isdisjoint(_reservations(item)):
            waiting[key] = "overlap"
        elif item.get("awaiting_snapshot"):
            waiting[key] = "waiting for coordinator readback"
            if state == "todo" and available:
                reserved.update(_reservations(item))
                unseen += 1
        elif not available or state == "backlog" and available <= unseen:
            waiting[key] = "capacity"
        else:
            (promote if state == "backlog" else starts).append(key)
            reserved.update(_reservations(item))
            used.add(key)
            available -= 1
    return {"start": starts, "promote": promote, "waiting": waiting, "idle": available}


def readback_delay(binding, previous, now):
    """Pace a failing read per revision. This receipt never permits a write."""
    previous = previous or {}
    failures = previous["failures"] if previous.get("binding") == binding else 0
    delays = (30, 90, 300)
    index = min(failures, len(delays) - 1)
    return {"binding": binding, "failures": index + 1, "until": now + delays[index]}


def prepare_dispatch(items, capacity, occupied, *, retrying=(), readback, promote=None):
    """Replan only proven skips. Invoke each adapter at most once per issue.

    True confirms a read or promotion. False proves no write and frees the
    reservation. None is uncertain or out of budget. Reserve that place for
    this poll and reconcile the durable intent before retrying a write.
    """
    rows = {item["id"]: item.copy() for item in items}
    if len(rows) != len(items):
        raise ValueError("duplicate issue")
    occupied, retrying = set(occupied), set(retrying)
    checked = {}
    while True:
        plan = schedule(list(rows.values()), capacity, occupied, retrying=retrying)
        for key in plan["start"] + plan["promote"]:
            if key in checked:
                continue
            backlog = rows[key]["state"] == "backlog"
            check = promote if backlog else readback
            result = check(key) if check else None
            checked[key] = result
            if result is False:
                rows[key]["hold"] = "backlog precondition changed" if backlog else "dispatch precondition changed"
                break
        else:
            pending = {}
            for action in ("start", "promote"):
                for key in plan[action]:
                    if checked[key] is not True:
                        pending[key] = action
                plan[action] = [key for key in plan[action] if checked[key] is True]
            plan["pending"] = pending
            return plan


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


def repair_scope(scope, failure, submission, claim, *, active_state, previous=None):
    """Bind a repair to its discovery record. Return (digest, dependency_pending).

    A clear scope permits fresh diagnosis, never dispatch on its own. The
    caller must check path permissions and re-read under the worker lease.
    """
    bound = dict(scope, hold=None)
    # overlap_groups names an unpinned component after its lowest issue ID.
    # A newly discovered neighbour may change that name alone.
    computed = bool(re.fullmatch(r"scope/[^/]+", scope.get("group") or ""))
    if computed:
        del bound["group"]
    binding = digest([bound, computed, failure, submission, claim])
    if previous is not None and previous != binding:
        raise ValueError("scope")
    hold = scope.get("hold")
    if hold is None:
        return binding, False
    if (hold != "dependency" or not active_state or scope.get("state") != active_state
            or not all(scope.get(k) for k in ("id", "revision", "interval", "fingerprint", "paths", "criteria"))
            or not failure.get("issue") or not submission or submission.get("state") != "submitted"
            or submission.get("id") != scope["id"] or submission.get("issue") != failure["issue"]
            or not claim or claim.get("identifier") != failure["issue"] or not claim.get("confirmed_at")
            or (claim.get("progress_started_at") or claim.get("state_started_at")) != scope["interval"]):
        raise ValueError("scope")
    return binding, True


def failure_action(failure, now, delays=(60, 300)):
    """Return the next eligible action for an exact authenticated failure."""
    if failure.get("kind") == "changes_requested":
        return "repair" if _verified_batch_review(failure) else "unverified"
    if failure.get("kind") == "review":
        return "repair" if _verified_review(failure) else "unverified"
    if failure.get("kind") == "conflict":
        return "repair" if _verified_conflict(failure) else "unverified"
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


def _sha(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{40}", value) is not None


def _positive(value):
    return type(value) is int and value > 0


def identify_repair(failure, jobs, members, rules, summaries=(), *, require_summary=False):
    """Select one member from a complete, authenticated failed attempt.

    The adapter binds the batch and all member diffs to its signed journal.
    Only exact operator-defined jobs, steps and instructions can authorize
    repairs. A required aggregation gate must fail on its own expected step.
    """
    if not isinstance(failure, dict) or not isinstance(jobs, dict):
        return None
    candidate = failure.get("candidate")
    if (not isinstance(candidate, dict) or failure.get("verified") is not True or failure.get("kind") != "code"
            or not failure.get("repository") or not failure.get("stage")
            or candidate.get("repository") != failure["repository"]
            or candidate.get("target") != failure["stage"]
            or not _positive(candidate.get("number"))
            or not all(_sha(candidate.get(k)) for k in ("head", "base", "tree"))
            or candidate["head"] != failure.get("head")
            or not all(_positive(failure.get(k)) for k in ("run_id", "attempt"))
            or not isinstance(members, (list, tuple)) or not members
            or not _positive(jobs.get("total_count")) or not isinstance(jobs.get("jobs"), list)
            or jobs.get("total_count") != len(jobs["jobs"])):
        return None
    if any(not isinstance(m, dict) or not isinstance(m.get("issue"), str) or not m["issue"].strip()
           or not _sha(m.get("head")) or not _valid_paths(m.get("paths")) for m in members):
        return None
    if any(len({m[field] for m in members}) != len(members) for field in ("issue", "head")):
        return None
    failed = []
    seen = set()
    gates = set()
    for job in jobs["jobs"]:
        if (not isinstance(job, dict) or not _positive(job.get("id")) or job["id"] in seen
                or not _positive(job.get("run_id")) or not _positive(job.get("run_attempt"))
                or job.get("run_id") != failure["run_id"]
                or job.get("run_attempt") != failure["attempt"]
                or job.get("head_sha") != candidate["head"] or job.get("status") != "completed"):
            return None
        seen.add(job["id"])
        if job.get("conclusion") in ("success", "skipped", "neutral"):
            continue
        if (job.get("conclusion") != "failure" or not isinstance(job.get("name"), str)
                or not isinstance(job.get("steps"), list)):
            return None
        if any(not isinstance(s, dict) or s.get("status", "completed") != "completed"
               or s.get("conclusion") not in ("failure", "success", "skipped", "neutral")
               for s in job["steps"]):
            return None
        steps = [s.get("name") for s in job["steps"] if s["conclusion"] == "failure"]
        if len(steps) != 1 or not isinstance(steps[0], str):
            return None
        key = job["name"], steps[0]
        if key in summaries:
            if key in gates or key in rules:
                return None
            gates.add(key)
        elif key in rules:
            failed.append((job["id"], key))
        else:
            return None
    if len(failed) != 1 or (require_summary and len(gates) != 1):
        return None
    job_id, key = failed[0]
    prefixes, criteria = rules[key]
    if (not isinstance(prefixes, (list, tuple)) or not prefixes
            or not all(isinstance(p, str) and p for p in prefixes)
            or not isinstance(criteria, str) or not criteria.strip()):
        return None
    owners = [m for m in members if any(p.startswith(tuple(prefixes)) for p in m["paths"])]
    if len(owners) != 1:
        return None
    owner = owners[0]
    paths = sorted(p for p in owner["paths"] if p.startswith(tuple(prefixes)))
    if "approved_paths" in owner and (not _valid_paths(owner["approved_paths"])
                                      or not set(paths).issubset(owner["approved_paths"])):
        return None
    return {**failure, "job_id": job_id, "job": key[0], "step": key[1], "issue": owner["issue"],
            "member": owner["head"], "paths": paths, "criteria": criteria}


def verified_refresh(issue, base, member, source, git, arrival, excluded):
    """Trace only recorded two-parent refreshes with reproducible Git trees.

    git(*args) returns stripped output or raises on any nonzero status.
    An adapter must reject missing receipts and errors. A repair can exempt
    its quarantined tip only. Publication must exclude every failed revision.
    """
    if not issue or not all(map(_sha, (base, member, source))):
        return False
    original, current = member, base
    for depth in range(32):
        if excluded(member):
            return False
        receipt = arrival(member)
        tree = git("rev-parse", member + "^{tree}")
        if not _sha(tree) or not receipt or not _sha(receipt.get("base")):
            return False
        old_base = receipt["base"]
        if receipt != {"issue": issue, "head": member, "tree": tree, "base": old_base}:
            return False
        if depth == 0 and old_base != current:
            return False
        if depth and (old_base == current or git("merge-base", old_base, current) != old_base):
            return False
        if member == source:
            return (git("merge-base", old_base, source) == old_base
                    and (depth == 0 or git("merge-tree", "--write-tree", base, source)
                         == git("rev-parse", original + "^{tree}")))
        parents = git("show", "-s", "--format=%P", member).split()
        if len(parents) != 2 or parents[0] != old_base or not _sha(parents[1]):
            return False
        if git("merge-tree", "--write-tree", old_base, parents[1]) != tree:
            return False
        member, current = parents[1], old_base
    return False


def conflict_repair(submission, arrival, target_base, *, repository, stage, interval,
                    approved_paths, criteria, git, probe):
    """Diagnose a conflict before a batch or CI run exists.

    The adapter authenticates both receipts and the current protected ref.
    git raises on error. probe returns (exit status, unmodified stdout).
    Never use a conflict tree as a candidate or a worker starting point.
    """
    key, tracker_id = submission.get("issue"), submission.get("id")
    source, base = submission.get("head"), submission.get("base")
    if (not all((key, tracker_id, repository, stage, interval)) or submission.get("state") != "submitted"
            or not all(map(_sha, (source, base, target_base))) or base == target_base
            or not isinstance(criteria, str) or not criteria.strip() or not approved_paths):
        return None
    tree = git("rev-parse", source + "^{tree}")
    if not _sha(tree) or arrival != {"issue": key, "base": base, "head": source, "tree": tree}:
        return None
    if (git("merge-base", base, source) != base or git("merge-base", base, target_base) != base
            or git("merge-base", target_base, source) in (target_base, source)):
        return None
    code, output = probe("merge-tree", "--write-tree", "--name-only", "--no-messages",
                         "-z", target_base, source)
    if type(code) is not int or code != 1 or not output.endswith("\0"):
        return None
    conflict_tree, *paths = output[:-1].split("\0")
    if (not _sha(conflict_tree) or not _valid_paths(paths)
            or not set(paths).issubset(approved_paths)):
        return None
    return dict(verified=True, lineage_verified=True, kind="conflict", issue=key,
                tracker_id=tracker_id, interval=interval, repository=repository, stage=stage,
                head=source, member=source, source=source, source_base=base, source_tree=tree,
                target_base=target_base, conflicts=sorted(paths), criteria=criteria)


def _valid_paths(paths):
    return (isinstance(paths, list) and 0 < len(paths) <= 128
            and all(isinstance(p, str) and p.isprintable() and len(p) <= 1024
                    and all(part not in ("", ".", "..") for part in p.split("/")) for p in paths)
            and len(paths) == len(set(paths)))


def _verified_review(repair):
    review = repair.get("review")
    if not isinstance(review, dict):
        return False
    return (repair.get("kind") == "review" and repair.get("verified") is True
            and repair.get("lineage_verified") is True and review.get("verified") is True
            and all(_sha(repair.get(k)) for k in ("head", "source_base", "source_tree"))
            and repair["head"] == repair.get("source") == repair.get("member") != repair["source_base"]
            and all(repair.get(k) and repair[k] == review.get(k) for k in
                    ("repository", "stage", "issue", "tracker_id", "interval", "head", "criteria"))
            and review.get("base") == repair["source_base"] and review.get("tree") == repair["source_tree"]
            and isinstance(review.get("finding"), str) and bool(review["finding"].strip())
            and isinstance(review["criteria"], str) and bool(review["criteria"].strip())
            and _valid_paths(review.get("paths"))
            and ("companion_test" not in review
                 or (len(review["paths"]) == 2 and review["companion_test"] == review["paths"][1])))


def review_repair(submission, arrival, review, *, repository, stage, interval, approved_paths, git,
                  approved_test_paths=()):
    """Return one scoped repair for an independently authenticated change request.

    The trusted adapter owns the review, path allowlist and Git object store.
    For a missing regression, it also verifies the source/test pairing and
    passes an independently authorized test inventory. Never infer either
    permission from a worker report or from the reviewer alone.
    """
    if (not submission or submission.get("state") != "submitted" or not arrival
            or not isinstance(review, dict) or not approved_paths):
        return None
    key, source, base = submission.get("issue"), submission.get("head"), submission.get("base")
    tree = arrival.get("tree")
    repair = dict(verified=True, lineage_verified=True, kind="review", issue=key,
                  tracker_id=submission.get("id"), interval=interval, repository=repository,
                  stage=stage, head=source, source=source, member=source, source_base=base,
                  source_tree=tree, criteria=review.get("criteria"), review=deepcopy(review))
    if (not _verified_review(repair) or not set(review["paths"]).issubset(approved_paths)
            or arrival != {"issue": key, "base": base, "head": source, "tree": tree}
            or git("rev-parse", source + "^{tree}") != tree or git("merge-base", base, source) != base):
        return None
    changed = git("diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", base, source)
    if not changed.endswith("\0"):
        return None
    files = set(changed[:-1].split("\0"))
    if "companion_test" in review:
        anchor, test = review["paths"]
        if (not isinstance(approved_test_paths, (set, frozenset))
                or test not in approved_test_paths or anchor not in files
                or not files.isdisjoint(approved_test_paths) or not files.issubset(approved_paths)):
            return None
    elif not set(review["paths"]).issubset(files):
        return None
    return repair


def _verified_conflict(repair):
    return (repair.get("kind") == "conflict" and repair.get("verified") is True
            and repair.get("lineage_verified") is True
            and all(_sha(repair.get(k)) for k in ("head", "source_base", "source_tree", "target_base"))
            and repair["head"] == repair.get("source") == repair.get("member")
            and repair["source_base"] != repair["target_base"]
            and all(repair.get(k) for k in ("issue", "tracker_id", "repository", "stage", "interval"))
            and _valid_paths(repair.get("conflicts"))
            and isinstance(repair.get("criteria"), str) and bool(repair["criteria"].strip()))


def _verified_batch_review(repair):
    """A change request on one quarantined member, distinct from a failed job."""
    candidate, review = repair.get("candidate"), repair.get("review")
    if not isinstance(candidate, dict) or not isinstance(review, dict):
        return False
    ids = review.get("ids")
    return (repair.get("verified") is True and repair.get("lineage_verified") is True
            and all(repair.get(k) for k in ("repository", "stage", "issue", "tracker_id", "interval"))
            and all(_sha(repair.get(k)) for k in ("source", "member", "head"))
            and all(_positive(repair.get(k)) for k in ("run_id", "attempt"))
            and _positive(candidate.get("number"))
            and candidate.get("repository") == repair["repository"]
            and candidate.get("target") == repair["stage"] and candidate.get("head") == repair["head"]
            and all(_sha(candidate.get(k)) for k in ("base", "tree"))
            and isinstance(repair.get("criteria"), str) and bool(repair["criteria"].strip())
            and set(review) == {"source", "ids", "paths", "confirmed_paths", "requires_owner", "digest"}
            and isinstance(review["digest"], str) and bool(re.fullmatch("[0-9a-f]{64}", review["digest"]))
            and review["source"] == repair["source"] and review["requires_owner"] is False
            and isinstance(ids, list) and 0 < len(ids) <= 100 and all(_positive(i) for i in ids)
            and len(ids) == len(set(ids)) and _valid_paths(review["paths"])
            and _valid_paths(review["confirmed_paths"])
            and set(review["confirmed_paths"]).issubset(review["paths"]))


def _verified_attempt(repair, repository, stage):
    candidate = repair.get("candidate") or {}
    return (repair.get("kind") == "code" and candidate.get("repository") == repository
            and candidate.get("target") == stage and candidate.get("head") == repair.get("head")
            and _positive(candidate.get("number"))
            and all(_sha(candidate.get(k)) for k in ("head", "tree", "base"))
            and all(_positive(repair.get(k)) for k in ("run_id", "attempt", "job_id"))
            and failure_action(repair, 0) == "repair")


def submission_hold(submission, repair, claim, *, repository, stage, issue, tracker_id, interval,
                    current_base=None, current_review=None):
    """Lift only the submission hold for a verified repair of the same claim.

    Other holds, live leases, dependencies and overlap checks still apply.
    """
    if not submission:
        return "missing submission" if repair else None
    if not (issue and tracker_id and submission.get("id") == tracker_id and submission.get("issue") == issue):
        return "submission identity changed"
    if not repair or submission.get("state") != "submitted":
        return submission.get("state") or "incomplete submission"
    if repair.get("source") != submission.get("head"):
        return "submitted"
    if (not interval or not repository or not stage or not claim
            or claim.get("identifier") != issue or not claim.get("confirmed_at")
            or (claim.get("progress_started_at") or claim.get("state_started_at")) != interval
            or repair.get("interval") != interval or repair.get("tracker_id") != tracker_id
            or repair.get("issue") != issue or repair.get("repository") != repository
            or repair.get("stage") != stage or repair.get("lineage_verified") is not True
            or not all(_sha(repair.get(k)) for k in ("source", "member"))
            or not isinstance(repair.get("criteria"), str) or not repair["criteria"].strip()):
        return "unverified repair"
    if repair.get("kind") == "conflict":
        if not _verified_conflict(repair) or repair["source_base"] != submission.get("base"):
            return "unverified repair"
        if current_base != repair["target_base"]:
            return "conflict base changed"
    elif repair.get("kind") == "review":
        if not _verified_review(repair) or repair["source_base"] != submission.get("base"):
            return "unverified repair"
        if repair["review"] != current_review:
            return "review changed"
    elif repair.get("kind") == "changes_requested":
        if not _verified_batch_review(repair):
            return "unverified repair"
        if repair["review"] != current_review:
            return "review changed"
    elif not _verified_attempt(repair, repository, stage):
        return "unverified repair"
    if claim.get("repair_claim") == repair["head"]:
        return "repair already dispatched"
    count = claim.get("repair_count", 0)
    if type(count) is not int or not 0 <= count < 2:
        return "repair limit reached"
    return None


def resolved_blocker(submission, repair, claim, decision, workflow_digest, **context):
    """Bind an operator clearance to one stopped claim and unchanged instructions.

    Only the operator can attest that the worker exited, the workspace was
    preserved and the blocker was resolved. Check the worker lease separately.
    """
    if (not decision or not claim or not isinstance(workflow_digest, str)
            or not re.fullmatch("[0-9a-f]{64}", workflow_digest)
            or not decision.get("blocker_id") or not repair
            or decision.get("issue") != context["issue"] or decision.get("id") != context["tracker_id"]
            or decision.get("workflow") != workflow_digest
            or decision.get("claim") != digest(claim) or decision.get("request") != digest(repair)
            or claim.get("continued_after") == decision["blocker_id"]
            or submission_hold(submission, repair, claim, **context) != "repair already dispatched"):
        return None
    return decision["blocker_id"]


def claim_repair(submission, repair, claim, **context):
    """Call inside the worker lease and persist before starting the turn."""
    if not repair or submission_hold(submission, repair, claim, **context) is not None:
        return None
    return dict(claim, repair_claim=repair["head"], repair_count=claim.get("repair_count", 0) + 1)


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


def completion_binding(owner, submission, repair, claim, *, repository, stage, issue, tracker_id, interval):
    """Bind a review to the current trusted submission, assignment and repair.

    This digest detects changes, not provenance. The caller authenticates all
    inputs and verifies the admitted member's lineage, including any refresh.
    """
    if (not all(isinstance(x, str) and x.strip() for x in (repository, stage, issue, tracker_id, interval))
            or not all(isinstance(x, dict) for x in (owner, submission, claim))
            or owner.get("identifier") != issue or owner.get("assignee") != claim.get("assignee")
            or not isinstance(owner.get("pulls"), list) or not owner["pulls"]
            or not all(isinstance(pin, dict) and pin for pin in owner["pulls"])
            or submission.get("issue") != issue or submission.get("id") != tracker_id
            or submission.get("state") != "submitted"
            or not all(_sha(submission.get(k)) for k in ("base", "head"))
            or submission["base"] == submission["head"]
            or claim.get("identifier") != issue or not isinstance(claim.get("confirmed_at"), str)
            or not claim["confirmed_at"].strip()
            or (claim.get("progress_started_at") or claim.get("state_started_at")) != interval):
        return None
    if repair is None:
        if claim.get("repair_claim") is not None or claim.get("repair_count", 0) != 0:
            return None
    elif (not isinstance(repair, dict) or repair.get("verified") is not True
          or repair.get("lineage_verified") is not True or repair.get("issue") != issue
          or repair.get("tracker_id") != tracker_id or repair.get("interval") != interval
          or repair.get("repository") != repository or repair.get("stage") != stage
          or repair.get("head") != claim.get("repair_claim")
          or not all(_sha(repair.get(k)) and repair[k] != submission["head"]
                     for k in ("head", "source", "member"))):
        return None
    return digest(["completion-v1", repository, stage, issue, tracker_id, interval,
                   owner, submission, repair, claim])


def verified_pull_set(expected, proofs, *, accepted_merges=None, covered=(), cleaned=()):
    """Require an exact assignment of independently verified merges to an issue.

    The adapter must first establish repository, ownership, immutable admission,
    member ancestry and current inclusion for each proof, and independently
    verify the disposition of each covered PR. No record here grants approval.
    """
    if (not isinstance(expected, list) or not expected or not isinstance(proofs, list)
            or len(expected) != len(proofs)):
        return False
    for numbers in (covered, cleaned):
        if (not isinstance(numbers, (list, tuple)) or not all(_positive(n) for n in numbers)
                or len(set(numbers)) != len(numbers)):
            return False
    if set(covered) != set(cleaned):
        return False
    for proof in proofs:
        if (not isinstance(proof, dict) or not _positive(proof.get("number"))
                or not isinstance(proof.get("branch"), str) or not proof["branch"].strip()
                or not all(_sha(proof.get(key)) for key in ("member", "merge", "head", "base"))
                or proof["base"] == proof["head"]):
            return False
        if proof["branch"].startswith("symphony-batches/") and proof["branch"] != "symphony-batches/" + proof["head"]:
            return False
    if any(len({p[key] for p in proofs}) != len(proofs) for key in ("number", "member", "merge")):
        return False
    batch_heads = [p["head"] for p in proofs if p["branch"].startswith("symphony-batches/")]
    if len(batch_heads) != len(set(batch_heads)):
        return False
    remaining = {p["number"]: p for p in proofs}
    if set(covered).intersection(remaining):
        return False
    if accepted_merges is not None and (
            not isinstance(accepted_merges, list) or not all(_sha(m) for m in accepted_merges)
            or len(accepted_merges) != len(proofs)
            or set(accepted_merges) != {p["merge"] for p in proofs}):
        return False
    # Resolve numbered pins first. A branch-only pin must have one possible
    # match. The single discoverable batch cannot absorb missing explicit PRs.
    wildcard = False
    branches = []
    for pin in expected:
        if not isinstance(pin, dict):
            return False
        if set(pin) == {"batch"} and pin["batch"] is True:
            if wildcard:
                return False
            wildcard = True
        elif set(pin) == {"branch"}:
            branches.append(pin["branch"])
        elif set(pin) in ({"branch", "number"}, {"branch", "number", "changeset"}) and _positive(pin["number"]):
            proof = remaining.pop(pin["number"], None)
            if (not proof or proof["branch"] != pin["branch"]
                    or "changeset" in pin and proof["member"] != pin["changeset"]):
                return False
        else:
            return False
    for branch in branches:
        matches = [n for n, p in remaining.items() if p["branch"] == branch]
        if len(matches) != 1:
            return False
        del remaining[matches[0]]
    if wildcard:
        return len(remaining) == 1 and next(iter(remaining.values()))["branch"].startswith("symphony-batches/")
    return not remaining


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
    if "completion_binding" in issue or "completion_binding" in review:
        current = issue.get("completion_binding")
        if (not isinstance(current, str) or not re.fullmatch("[0-9a-f]{64}", current)
                or review.get("completion_binding") != current):
            return False
    if not all(proof.get(k) == issue[k] for k in ("id", "repository", "interval", "scope")):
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
    receipt = proof.get("release")
    if not isinstance(receipt, dict) or receipt.get("verified") is not True:
        return False
    for key in ("id", "interval", "scope", "repository", "target", "member"):
        if (receipt.get(key) != review.get(key) or proof.get(key) != review.get(key)
                or key in issue and issue[key] != review.get(key)):
            return False
    if (receipt.get("merge") != proof["merge"] or not receipt.get("applied_scope")
            or receipt["applied_scope"] != review.get("release_scope")
            or receipt.get("review_sha256") != digest(review)
            or receipt.get("receipt_sha256") != digest({k: v for k, v in receipt.items() if k != "receipt_sha256"})):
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
