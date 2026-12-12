"""Verify provider artifacts and bind applied components to an accepted issue."""

import hashlib
import io
import json
import re
import stat
import zipfile


def _object(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError("duplicate receipt field")
    return value


def artifact_json(archive, digest, name):
    """Read one bounded JSON object without extracting files.

    Supply the digest from the authenticated provider, never from the archive.
    The adapter must also cap transfer sizes and verify run and artifact ownership.
    """
    if not isinstance(archive, bytes) or not archive or len(archive) > 64 * 1024 * 1024:
        raise ValueError("invalid archive size")
    if digest != "sha256:" + hashlib.sha256(archive).hexdigest():
        raise ValueError("artifact digest mismatch")
    with zipfile.ZipFile(io.BytesIO(archive)) as bundle:
        matches = [info for info in bundle.infolist() if info.filename == name]
        if len(matches) != 1:
            raise ValueError("missing or duplicate receipt")
        entry = matches[0]
        if (entry.orig_filename != name or entry.flag_bits & 1 or entry.file_size > 256 * 1024
                or stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG)):
            raise ValueError("invalid receipt entry")
        result = json.loads(bundle.read(entry).decode("utf-8"), object_pairs_hook=_object)
        if not isinstance(result, dict):
            raise ValueError("expected receipt object")
        return result


def _sha(value):
    return isinstance(value, str) and re.fullmatch("[a-f0-9]{40}", value)


def _text(value):
    return isinstance(value, str) and value.strip() == value and bool(value)


def bind_release(review, proof, source, *, resolve, covers, validate=None):
    """Build the release portion of a queue_policy.eligible_done proof.

    Only the trusted adapter supplies the three callbacks. Resolve each component
    against authoritative release records. Check containment and current effects
    independently. A live check must authenticate the exact canonical statement.
    Provider errors must leave the issue open.
    """
    if not isinstance(review, dict) or not isinstance(proof, dict) or not _sha(source):
        return None
    required = review.get("requires")
    fields = ("repository", "id", "interval", "scope", "member", "target")
    if (required not in ("production", "live") or not _sha(proof.get("merge"))
            or not _sha(proof.get("member")) or proof.get("contained") is not True
            or proof.get("member_verified") is not True
            or any(not _text(proof.get(k)) or review.get(k) != proof[k] for k in fields)):
        return None
    components = review.get("release_scope")
    criteria = review.get("criteria")
    if (not isinstance(components, list) or not components or not all(map(_text, components))
            or components != sorted(set(components)) or not isinstance(criteria, dict)
            or not criteria or not all(_text(k) and _text(v) for k, v in criteria.items())):
        return None
    if covers(proof, source, review) is not True:
        return None
    records = []
    for component in components:
        record = resolve(source, component)
        if (not isinstance(record, dict) or record.get("repository") != proof["repository"]
                or record.get("source") != source or record.get("component") != component
                or record.get("outcome") != "applied"
                or not all(type(record.get(k)) is int and record[k] > 0 for k in ("run", "attempt", "artifact"))
                or not _text(record.get("digest"))
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", record["digest"])):
            return None
        records.append({k: record[k] for k in ("component", "run", "attempt", "artifact", "digest")})

    result = {k: proof[k] for k in (*fields, "merge")}
    result.update(source=source, applied_scope=list(components), records=records)
    # Keep the exact review binding after the callback returns. The queue may
    # have refreshed the issue, proof or acceptance criteria in the meantime.
    encoded = json.dumps(review, sort_keys=True, separators=(",", ":")).encode()
    review_sha256 = hashlib.sha256(encoded).hexdigest()
    if required == "live":
        statement = {"version": 1, "decision": "live criteria met", "criteria": criteria,
                     "review_sha256": review_sha256, "release": result}
        message = json.dumps(statement, sort_keys=True, separators=(",", ":")).encode()
        if validate is None or validate(message) is not True:
            return None
        result.update(live_validated=True, statement_sha256=hashlib.sha256(message).hexdigest())
    result.update(review_sha256=review_sha256, verified=True)
    # Detect accidental mutation of the source or deployment records between
    # verification and use. This checksum cannot authenticate an untrusted input.
    body = json.dumps(result, sort_keys=True, separators=(",", ":")).encode()
    result["receipt_sha256"] = hashlib.sha256(body).hexdigest()
    return result
