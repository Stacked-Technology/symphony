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
                or any(result.get(k) != subject[k] for k in ("repository", "base", "member", "tree"))):
            return None
        criteria[key] = item["reason"]
        evidence[key] = _digest([challenge, item, result])
    return {"criteria": criteria, "evidence": evidence, "requires": level}
