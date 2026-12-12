"""Bind a trusted independent assessment to evidence for a single change.

The provider owns provenance. It supplies the actual changed lines and test
results from an admitted attempt. Reviewer text cannot create either input.
"""
import hashlib
import json
import re

_OID = re.compile("[a-f0-9]{40}")
_LEVELS = ("merge", "production", "live")


def _digest(value):
    data = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(data).hexdigest()


def _text(value):
    return isinstance(value, str) and bool(value.strip())


_SOURCE = ("source_head", "source_base", "completion_binding")
_BATCH = ("batch_head", "batch_tree", "batch_merge")
_RAW = re.compile(r":(000000|100644|100755) (000000|100644|100755) "
                  r"([a-f0-9]{40}) ([a-f0-9]{40}) ([AMD])")


def _delta(git, base, head):
    """Compare old and new modes and full object IDs, including deletions."""
    raw = git("diff-tree", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-abbrev",
              "--raw", "-r", "-z", "--no-commit-id", base, head)
    if not isinstance(raw, str) or not raw.endswith("\0"):
        return None
    fields = raw[:-1].split("\0")
    if len(fields) % 2:
        return None
    entries = {}
    for header, path in zip(fields[::2], fields[1::2]):
        m = _RAW.fullmatch(header)
        if (not m or not path.isprintable() or "\\" in path or path in entries
                or any(p in ("", ".", "..") for p in path.split("/"))):
            return None
        for mode, blob, absent in ((m[1], m[3], "A"), (m[2], m[4], "D")):
            if (mode == "000000") != (m[5] == absent) or (blob == "0" * 40) != (m[5] == absent):
                return None
        entries[path] = header
    return entries


def batch_member(candidate, arrivals, issue, merge, *, git):
    """Isolate a member in an ordered, disjoint batch using trusted Git facts.

    Supply exactly one authenticated arrival per member, in admission order.
    The caller verifies provenance, the current issue and original submission
    lineage, protected merge, admission and test results independently.
    The trusted Git reader must raise on errors and preserve NUL delimiters.
    """
    if not isinstance(candidate, dict) or not isinstance(arrivals, list) or not _text(issue):
        return None
    base, head, tree, members = (candidate.get(k) for k in ("base", "head", "tree", "changesets"))
    if (not isinstance(members, list) or not 1 <= len(members) == len(arrivals) <= 32
            or not all(_text(x) and _OID.fullmatch(x) for x in (base, head, tree, merge, *members))
            or len(set((base, head, merge, *members))) != 3 + len(members)):
        return None
    if (git("show", "-s", "--format=%T %P", merge).split() != [tree, base, head]
            or git("rev-parse", head + "^{tree}") != tree):
        return None
    current, combined, issues, result = head, {}, set(), None
    for member, receipt in zip(reversed(members), reversed(arrivals)):
        if not isinstance(receipt, dict):
            return None
        owner = receipt.get("issue")
        member_tree = git("rev-parse", member + "^{tree}")
        if (not _text(owner) or owner in issues or not _OID.fullmatch(member_tree)
                or receipt != dict(issue=owner, base=base, head=member, tree=member_tree)):
            return None
        issues.add(owner)
        parents = git("show", "-s", "--format=%P", current).split()
        if (len(parents) != 2 or not _OID.fullmatch(parents[0]) or parents[1] != member
                or git("merge-base", "--all", parents[0], member).split() != [base]):
            return None
        # A chain link must apply only this member's exact base-relative changes.
        delta = _delta(git, base, member)
        if (not delta or not combined.keys().isdisjoint(delta) or _delta(git, parents[0], current) != delta):
            return None
        combined.update(delta)
        if owner == issue:
            result = dict(member=member, tree=member_tree, base=base, paths=sorted(delta),
                          batch_head=head, batch_tree=tree, batch_merge=merge)
        current = parents[0]
    if current != base or not result:
        return None
    # Treat differently cased paths and a file replacing a directory as conflicts.
    paths = {p.casefold() for p in combined}
    for path in paths:
        parents = path.split("/")[:-1]
        if any("/".join(parents[:i]) in paths for i in range(1, len(parents) + 1)):
            return None
    if len(paths) != len(combined) or _delta(git, base, head) != combined:
        return None
    return result


def assessment_key(subject, requirements):
    """Invalidate prior answers on any scope, claim, target or candidate drift."""
    if not isinstance(subject, dict) or not isinstance(requirements, dict) or not requirements:
        return None
    if not all(_text(k) and _text(v) for k, v in requirements.items()):
        return None
    if not all(_text(subject.get(k)) for k in ("repository", "target", "id", "interval", "scope")):
        return None
    for key in ("base", "member", "tree"):
        if not _text(subject.get(key)) or not _OID.fullmatch(subject[key]):
            return None
    if subject["member"] == subject["base"] or subject.get("minimum") not in _LEVELS:
        return None
    if any(k in subject for k in _SOURCE):
        source, base, binding = (subject.get(k) for k in _SOURCE)
        # A direct submission has exactly the admitted base. A recorded refresh
        # must change both. The caller must separately prove the Git lineage.
        if (not all(_text(x) and _OID.fullmatch(x) and x != "0"*40 for x in (source, base))
                or source == base or not _text(binding) or not re.fullmatch("[a-f0-9]{64}", binding)
                or (source == subject["member"]) != (base == subject["base"])):
            return None
    if any(k in subject for k in (*_BATCH, "batch_paths")):
        paths = subject.get("batch_paths")
        if (not all(_text(subject.get(k)) and _OID.fullmatch(subject[k]) for k in _BATCH)
                or not isinstance(paths, list) or not paths or not all(map(_text, paths))
                or paths != sorted(set(paths))):
            return None
    return _digest([subject, requirements])


def _anchor(lines, key, quote):
    if not _text(quote) or len(quote.strip()) < 8:
        return False
    candidates = lines.get(key)
    return (isinstance(candidates, (list, tuple))
            and any(isinstance(line, str) and line.strip() == quote.strip() for line in candidates))


def acceptance(subject, requirements, review, *, code, tests, passed):
    """Produce criterion evidence or hold. Never perform a tracker transition.

    code maps paths to added lines. tests maps (path, case name) to added
    assertion lines inside that case, as parsed by the provider. passed maps
    (path, case name) to a trusted execution receipt for the exact member.
    The challenge binds the assessment to the full issue and minimum gate.
    Independently check membership, merge, release and tracker state later.
    """
    challenge = assessment_key(subject, requirements)
    if not challenge or not isinstance(review, dict) or review.get("challenge") != challenge:
        return None
    level = review.get("requires")
    if (review.get("verdict") != "accept" or level not in _LEVELS
            or _LEVELS.index(level) < _LEVELS.index(subject["minimum"])):
        return None
    findings = review.get("findings")
    if not isinstance(findings, list) or len(findings) != len(requirements):
        return None
    if not all(isinstance(x, dict) and x for x in (code, tests, passed)):
        return None
    if any(not isinstance(k, tuple) or len(k) != 2 or k[0] in code for k in tests):
        return None
    if "batch_paths" in subject and not (set(code) | {path for path, _ in tests}) <= set(subject["batch_paths"]):
        return None
    criteria, evidence = {}, {}
    for item in findings:
        if not isinstance(item, dict):
            return None
        key = item.get("criterion")
        if not _text(key) or key not in requirements or key in criteria or not _text(item.get("reason")):
            return None
        if not _text(item.get("path")) or not _anchor(code, item["path"], item.get("quote")):
            return None
        path, case = item.get("test_path"), item.get("case")
        if (not _text(path) or not _text(case) or item.get("assertion") == case
                or not _anchor(tests, (path, case), item.get("assertion"))):
            return None
        result = passed.get((path, case))
        if (not isinstance(result, dict) or result.get("status") != "passed"
                or not _text(result.get("receipt"))
                or any((k in result) != (k in subject) or result.get(k) != subject.get(k)
                       for k in _SOURCE + _BATCH)
                or any(result.get(k) != subject[k] for k in ("repository", "base", "member", "tree"))):
            return None
        criteria[key] = item["reason"]
        evidence[key] = _digest([challenge, item, result])
    return {"criteria": criteria, "evidence": evidence, "requires": level}
