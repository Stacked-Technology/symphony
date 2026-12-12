# Discovering implementation work

[Queue discovery](../tools/queue_discovery.py) supplies eligibility decisions
to a trusted tracker adapter. It has no credentials, mutations, subprocesses,
or network access. Pin it with the coordinator, outside worker checkouts.
[Queue policy](queue-policy.md) remains responsible for capacity and ranking.

## Reading the queue

On a full poll, page through the relevant open and queued states in the
configured project. Include owned work that needs to resume. Never replace
an operator hold or an explicitly owned issue with a discovered entry. Reject
an incomplete page set and keep the previous work safe. A retry for a single
issue must not promote other work.

A complete issue list can still contain partial nested connections. For
GraphQL sources, use `complete_connections(issue, fields, read_next)` for
labels and dependencies. Include `id`, `updatedAt` and the full issue
projection outside these fields. Each connection provides `nodes` with stable
IDs and `pageInfo` with `hasNextPage` and an `endCursor` for continuations.
The trusted callback receives a field and cursor and returns the same issue
projection with the requested page. Up to four additional reads are allowed
per issue by default. Bound the cost across a full poll too, and rotate
which issue gets the first read. Preserve owner reservations on errors.
Defer the affected issue until all pages are complete on one revision.
Recheck dependencies and labels before promotion or dispatch.

Pass a normalized item to `classify`. The following inputs come from the
tracker and the adapter's authority checks.

| Fields | Meaning |
|---|---|
| `id`, `identifier`, `repository`, `team`, `project` | Stable issue and deployment identity |
| `revision`, `created` | Exact tracker revision and creation time |
| `title`, `description`, `labels`, `priority` | Current text, label names and integer priority from 0 through 4 |
| `unassigned`, `permitted`, `dependencies_clear` | Independently checked booleans, all required |

Supply an operator-owned `allowed(path)` predicate for exact repository paths.
Pass private exclusions using `exclude`. Restrict changes to approved areas
of that repository. The issue cannot change the operator policy. Preserve
all other gates even when an urgent label sets the highest priority or a
fast label breaks a tie.

## Recognizing scope

A directly actionable title such as **Fix compact date rendering** can have
a structured description.

```text
Paths:
- src/render_date.py
- tests/test_render_date.py
Acceptance criteria:
- The smallest supported display renders the complete date.
- Preserve existing output on wider displays.
```

The classifier checks the action in the title, the path list and explicit
criteria. Labels such as Bug or Feature may route a symptom report for
independent review. They cannot authorize implementation. Questions,
proposals, decisions and instructions to defer remain on hold.

A hold is
non-dispatchable. When `review_pending` is true, an independent, trusted
reviewer may inspect the issue and bind exact paths and criteria to this
revision. The reviewer returns `approved` as a boolean with `id`,
`identifier`, `revision`, `fingerprint`, `paths` and `criteria`. Pass the
result in `review` on a fresh read. Untrusted issue text and worker reports
cannot provide that review. A changed revision, owner, dependency, or scope
requires fresh verification. A review cannot clear a hard exclusion.

## Dispatch and recovery

1. Call `dispatch_scopes` before ranking. Each entry supplies exact `paths`,
   logical `resources` shared by a source and its tests, and an optional
   list of approved `groups`. Include the current `hold` from classification.
   A scope spanning multiple named groups waits for review. An unselected
   issue touching two files cannot make independent owners of those files
   conflict. Use `overlap_groups` only for offline analysis of connected
   components. It combines conflicts transitively.
2. Pass the returned group, resources and hold to `queue_policy.schedule`
   or `prepare_dispatch`. Include current leases in `occupied` and outstanding
   timer claims in `retrying`. Only promote the returned shortfall. Before
   each promotion and worker start, recheck the tracker state, revision,
   scope, owner and dependencies. Keep the issue's exclusive lease.
3. Store the issue identity, classification, state interval and exact
   approved paths privately. On a state transition, require proof of the
   coordinator's own promotion or claim and the same scope fingerprint.
   The fingerprint excludes state and revision to permit that specific
   transition. It cannot substitute for a revision or interval check.
4. Verify the actual changed files against the approved scope before
   submission. Independent review, checks, protected admission, production
   permissions and issue completion each retain their own evidence rules.

For example, the trusted adapter can keep direct reservations across polls
without copying issue descriptions or granting a new claim.

```python
bindings, carry = dispatch_scopes(
    scopes, owners=reserved_ids, previous=last_scopes, protected=last_carry
)
rows = [dict(item, **bindings[item["id"]]) for item in candidates]
plan = schedule(rows, capacity, occupied, retrying=timer_ids)
```

Use one stable key per issue across all inputs. Entries must already be
validated. Include active, retained, submitted and retrying work in
`reserved_ids`. Include the last complete scopes for unreadable owners
in `last_scopes`. Save `carry` with the private snapshot and pass it as
`last_carry` on the next poll. An owner whose scope changes keeps its
previous reservations until explicit reconciliation. Missing data alone
cannot establish release. Supply only approved candidates to `schedule`
and keep submitted or otherwise held work ineligible. A reservation never
confers permission to dispatch.

Run `python3 -m unittest discover -s tools -p test_queue_discovery.py` to
exercise priority, exclusions, overlap, stale reviews and path constraints.
