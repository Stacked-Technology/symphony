"""Pure eligibility checks for newly discovered implementation work.

The caller owns the tracker, the repository policy, and independent reviews.
Issue text and labels never confer release or infrastructure authority.
"""

import hashlib
import json
import re
import unicodedata


def complete_connections(issue, fields, read_next, *, max_reads=4):
    """Finish bounded GraphQL connections on a single issue revision.

    The adapter supplies a trusted read_next(field, cursor) returning the same
    issue projection. Reject drift, malformed pages, and repeated node IDs.
    The caller must isolate a failed issue and recheck it before dispatch.
    """
    fields = tuple(fields)
    if type(max_reads) is not int or max_reads < 0 or not fields or len(set(fields)) != len(fields):
        raise ValueError("invalid connection request")

    def identity(node):
        if not isinstance(node, dict):
            raise ValueError("missing issue")
        return {key: value for key, value in node.items() if key not in fields}

    original = identity(issue)
    if not all(isinstance(original.get(k), str) and original[k].strip() for k in ("id", "updatedAt")):
        raise ValueError("missing issue identity")
    binding = json.dumps(original, sort_keys=True)
    result = dict(issue)
    for field in fields:
        nodes, cursors, seen = [], set(), set()
        page = issue[field]
        while True:
            if not isinstance(page, dict) or not isinstance(page.get("pageInfo"), dict):
                raise ValueError("invalid connection")
            more = page["pageInfo"].get("hasNextPage")
            if type(more) is not bool or not isinstance(page.get("nodes"), list):
                raise ValueError("invalid connection")
            if not page["nodes"] and (more or cursors):
                raise ValueError("empty partial page")
            for node in page["nodes"]:
                uid = node.get("id") if isinstance(node, dict) else None
                if not isinstance(uid, str) or not uid.strip() or uid in seen:
                    raise ValueError("invalid or duplicate node")
                seen.add(uid)
                nodes.append(node)
            if not more:
                break
            cursor = page["pageInfo"].get("endCursor")
            if not isinstance(cursor, str) or not cursor.strip() or cursor in cursors or max_reads <= 0:
                raise ValueError("incomplete connection")
            cursors.add(cursor)
            max_reads -= 1
            current = read_next(field, cursor)
            if json.dumps(identity(current), sort_keys=True) != binding:
                raise ValueError("issue changed during read")
            page = current[field]
        result[field] = dict(nodes=nodes, pageInfo={"hasNextPage": False})
    return result


def fingerprint(item):
    """Bind the work, not the coordinator's own state transitions."""
    scope = {k: item[k] for k in ("repository", "team", "project", "id", "identifier",
                                  "title", "description", "labels", "priority", "created")}
    scope["labels"] = sorted(scope["labels"])
    return hashlib.sha256(json.dumps(scope, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def ordering(priority, labels):
    """A fast hint breaks priority ties. Explicit urgency sets highest priority."""
    tags = {tag.strip().casefold() for tag in labels}
    if type(priority) is not int or priority not in range(5):
        raise ValueError("invalid priority")
    return {"priority": 1 if "urgent" in tags else priority, "fast": "fast" in tags}


def _normal(text):
    return " ".join(unicodedata.normalize("NFKC", text).casefold().split())


# This grammar recognizes implementation, never approval. Unstructured work
# still needs an independent disposition before the scheduler can see it.
_ACTION = re.compile(r"^(?:fix|add|implement|restore|prevent|support|correct|handle|remove|"
                     r"improve|update|replace|show|hide|keep|allow|preserve|validate|"
                     r"render|make|ensure|avoid|reduce|display|stop|test|cover|repair)\b")
_DEFER = re.compile(
    r"\b(?:discussion|discuss|explore|exploratory|investigate|discovery|brainstorm|"
    r"propos(?:e|al|ed|ing)|design review|research|planning|plan|decision|roadmap|audit|spike|epic|rfc|"
    r"evaluat(?:e|ing|ion)|consider(?:ing)?|determine|decide|assess(?:ment)?|whether|feasibility|"
    r"ideas?|suggest(?:ion|ed)?|hypothesis|questions?|options analysis|proof of concept|"
    r"approval|sign.?off|authorization|owner only|human|manual|on hold|hold|"
    r"revisit|paused?|blocked|deferred|unapproved|draft|wip|tbd|do not start|"
    r"(?:do not|don['’]?t|must not|never|cannot|can['’]?t|no) (?:start|work|begin|dispatch|"
    r"promote|implement(?:ation)?|code|coding|build|proceed|schedule|assign|pick up|changes?)|"
    r"not (?:for implementation|actionable|approved|ready|yet)|defer|postpone|backburner|"
    r"awaiting|pending|on ice|not now|wait for feedback|blocked by|"
    r"pending review|pending decision|until|depends? on|after review|"
    r"needs review|ask first|assigned to|waiting (?:on|for)|wait (?:on|for)|"
    r"external owner|owned by|prerequisites?|production|rollout|deploy(?:ment)?|"
    r"publish|release|credentials?|secrets?|permissions?|infrastructure)\b")
_PATH = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_][A-Za-z0-9_.-]*)+")
_SECTION = re.compile(r"(paths?|files?|acceptance(?: criteria)?|tests?)\s*:\s*(.*)", re.I)


def _structured(description):
    """Every nonblank line must belong to the bounded checklist."""
    paths, criteria = [], {}
    section = None
    for line in description.splitlines():
        line = line.strip().removeprefix("- ").strip()
        if not line:
            continue
        header = _SECTION.fullmatch(line)
        if header:
            section = header[1].casefold()
            line = header[2].strip()
            if not line:
                continue
        elif section is None:
            return None
        if section.startswith(("path", "file")):
            for path in line.split(","):
                candidate = path.strip()
                if candidate.startswith("`") and candidate.endswith("`"):
                    candidate = candidate[1:-1]
                paths.append(candidate)
        else:
            label = "test" if section.startswith("test") else "acceptance"
            criteria[f"{label}-{len(criteria) + 1}"] = line
    if not any(k.startswith("acceptance-") for k in criteria):
        return None
    return paths, criteria


def _valid_scope(paths, criteria, allowed):
    return (isinstance(paths, list) and 0 < len(paths) <= 12
            and all(isinstance(p, str) and len(p) <= 240 and _PATH.fullmatch(p)
                    and ".." not in p and not p.endswith(".") and allowed(p) for p in paths)
            and len({p.casefold() for p in paths}) == len(paths)
            and isinstance(criteria, dict) and 0 < len(criteria) <= 16
            and all(isinstance(k, str) and 0 < len(k.strip()) <= 100
                    and isinstance(v, str) and 12 <= len(v.strip()) <= 1200
                    and len(v.split()) >= 3 for k, v in criteria.items()))


def classify(item, allowed, *, exclude=(), review=None):
    """Return scope or a hold reason. External reviews never override hard gates.

    `allowed` is an operator-owned predicate over exact repository-relative
    paths. `review` must come from the trusted review service, never a card.
    """
    title = _normal(item["title"])
    body = item["description"]
    tags = [_normal(t) for t in item["labels"]]
    text = _normal(" ".join([title, body, *tags]))
    identity = {**ordering(item["priority"], tags), "fingerprint": fingerprint(item)}

    def hold(reason, requested=False):
        return dict(identity, hold=reason, review_pending=requested)

    if item.get("unassigned") is not True or item.get("permitted") is not True:
        return hold("ownership or state")
    if item.get("dependencies_clear") is not True:
        return hold("dependency")
    if not title or not body.strip() or len(body) > 12000 or len(title) > 300:
        return hold("incomplete scope")
    if _DEFER.search(text) or any(_normal(term) in text for term in exclude):
        return hold("restricted or deferred scope")
    if "?" in title:
        return hold("no implementation mandate")
    if not _ACTION.match(title) or len(title.split()) < 2:
        # Category labels can route a symptom report for independent review.
        # They can never upgrade it directly into an implementation mandate.
        if not {"bug", "feature", "implementation"} & set(tags):
            return hold("no implementation mandate")
        if review is None:
            return hold("independent scope review", True)
    if review is None:
        result = _structured(body)
        if not result or not result[0]:
            return hold("independent scope review", True)
        paths, criteria = result
    else:
        if (not isinstance(review, dict) or review.get("approved") is not True
                or any(review.get(k) != item[k] for k in ("id", "identifier", "revision"))
                or review.get("fingerprint") != identity["fingerprint"]):
            return hold("stale or unverified scope review")
        paths, criteria = review.get("paths"), review.get("criteria")
    if not _valid_scope(paths, criteria, allowed):
        return hold("invalid scope or excluded paths")
    return dict(identity, hold=None, review_pending=False, paths=sorted(paths), criteria=dict(criteria))


def overlap_groups(entries):
    """Compute connected components for offline analysis, not worker selection.

    Use dispatch_scopes for dispatch. Unselected entries can otherwise
    connect unrelated work through a common neighbour.

    An entry can provide a pinned group from the operator's existing catalog.
    A bridge between two pinned groups cannot silently rename either one.
    """
    leaders = {key: key for key in entries}

    def find(key):
        while leaders[key] != key:
            leaders[key] = leaders[leaders[key]]
            key = leaders[key]
        return key

    owners = {}
    for key, entry in entries.items():
        tokens = {("file", p.casefold()) for p in entry["paths"]}
        tokens.update(("resource", r.casefold()) for r in entry.get("resources", []))
        for token in tokens:
            a, b = find(key), find(owners.setdefault(token, key))
            leaders[max(a, b)] = min(a, b)
    pinned = {}
    for key, entry in entries.items():
        pinned.setdefault(find(key), set()).update(entry.get("groups", []))
    result = {}
    for key in entries:
        group = find(key)
        names = pinned[group]
        result[key] = None if len(names) > 1 else next(iter(names), "scope/" + group)
    return result


def dispatch_resources(entry):
    """Return normalized direct conflicts, keeping paths and logical resources distinct."""
    return sorted({"path/" + path.casefold() for path in entry.get("paths", ())}
                  | {"resource/" + name.casefold() for name in entry.get("resources", ())})


def _binding(key, entry):
    groups = set(entry.get("groups", ()))
    resources = dispatch_resources(entry)
    if len(groups) == 1:
        group, = groups
    elif groups or not resources:
        group = None
    else:
        group = "scope/" + key
    hold = "ambiguous work groups" if len(groups) > 1 else entry.get("hold")
    fields = dict(group=group, resources=resources, hold=hold)
    tokens = set(resources) | {"group/" + name for name in groups}
    if group:
        tokens.add("group/" + group)
    return fields, tokens


def dispatch_scopes(entries, owners=(), *, previous=None, protected=None):
    """Resolve direct conflicts against known owners before ranking work.

    Pass confirmed owners separately from candidates. Keep previously observed
    resources reserved through a partial read or scope change. The returned
    protection map is blocking evidence only, never permission to resume.
    """
    previous, protected = previous or {}, protected or {}
    bindings, tokens = {}, {}
    for key, entry in entries.items():
        bindings[key], tokens[key] = _binding(key, entry)

    reservations, carry = {}, {}
    for key in set(owners):
        current = tokens.get(key, set())
        earlier = set(protected.get(key, ()))
        if key in previous:
            earlier.update(_binding(key, previous[key])[1])
        if earlier - current:
            carry[key] = sorted(earlier | current)
            if key in bindings and not bindings[key]["hold"]:
                bindings[key]["hold"] = "reserved work group changed"
        for token in current | earlier:
            reservations.setdefault(token, set()).add(key)

    for key, fields in bindings.items():
        if not fields["hold"] and any(reservations.get(token, set()) - {key} for token in tokens[key]):
            fields["hold"] = "existing implementation or submission in this group"
    return bindings, carry
