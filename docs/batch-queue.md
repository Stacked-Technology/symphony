# Independent preparation under a single delivery owner

Use [batch_queue.py](../tools/batch_queue.py) in the trusted delivery adapter.
The existing delivery loop remains the sole publisher. Call `advance` at
inventory load and while an admitted PR is pending. Supply the repository,
target, exact base, a validator version, the ordered candidate plans, reserved
work, current epoch seconds, a bounded local preparation callback and a fresh
base reader. Use an owner-only directory outside all worker checkouts.

1. Build plans with the existing dependency and priority order. Group members
   that require a combined review. Pass each plan as a list of entries with
   `id`, `commit`, `paths`, and unresolved `dependencies`. Include trusted
   `resources` for shared state such as a schema or a single test environment.
   Include pending work in `reserved` and preserve an explicit `hold` on any
   other blocked plan. Review exact Git paths, including both sides of renames.
   If an imported bundle disappears, use `reserve_unavailable` only when the
   trusted store still has the exact intake ref, commit and tree for the
   current base. Supply those verified entries and their shared resources.
   The `authorized(item)` callback must confirm the current owner, scope,
   approval and retained identity. The `paths(base, commit)` callback must
   recover every changed path independently. Append the returned groups to
   `reserved` and record the affected issue, revision and hold reason.
   Missing or conflicting proof and store failures stop inventory selection.
   The returned groups grant no permission to publish a missing input.
2. The adapter can prepare disjoint plans concurrently. Each callback receives
   the base and one plan. Verify the merge tree, review scope and run eligible
   checks locally. Return the exact `base`, ordered `changesets` and `tree`.
   Return `None` on a definitive failure. Only transient I/O errors retry,
   after one and five minutes. Bound each provider or subprocess operation.
   Never use this callback to dispatch hosted jobs, publish or approve a PR.
3. A failed or waiting plan reserves only its footprint. Dependent work stays
   held. The first successful independent plan in priority order can advance.
   A result contains per-plan states and at most one selection. The persistent
   cache key includes repository, target, base, contents, scope and validator.
   Change the validator version when check inputs change. Read the branch
   once on an empty poll with a local base. Recheck it after a fetch, after
   preparing work and before claiming a candidate.
4. Call `rotate_published` in the serialized progress poll with the current
   journal, waiting journals in order and a `prepared` flag for new work.
   Supply `observe(record, parked=...)` and `move(record, park=..., action=...)`.
   Return `review` for the active PR only after verifying settled CI and an
   outstanding review. A waiting PR can return `resume`, `stale` or `repair`
   to request the corresponding recovery path. Keep ambiguous states held.
   If local authorization can change, pass `can_resume(record)` to verify
   the exact current scope before a cleared review can displace the active
   PR. Repeat that check under the admission lease before restoring it.
   A revoked PR stays parked while an authorized PR can advance.
   If every PR still needs review and no work is prepared, journals stay put.
   Each poll can move one journal. A later poll must observe the waiting PRs
   again before restoring one to the empty active journal.
5. Implement `move` using `move_published` under the shared admission lease.
   Before parking, the authorization callback must verify the
   exact current PR, target, settled CI attempt and absence of a pending merge.
   The function moves the published journal atomically under the original
   intent lock. Keep the waiting PR's members and shared resources reserved
   across restarts. Recheck reviewer requests and surface the exact decision
   to the [designated owner](../tools/DECISION_DELIVERY.md). Route changes
   requested through the existing scoped repair path.
6. Before claiming, reselect with all waiting work reserved under the same
   admission lease. Recheck current owner, base, head and tree before taking
   any protected action. Resume a parked PR only after checking for new
   activity. A stale candidate must go back to the existing rebase and
   revalidation process. Keep runner admission serialized wherever a single
   provider reservation is required. Parallel local checks grant no authority
   to reuse a stale CI result.

For example, if A waits for review after CI, B touches a different component,
and C edits A's schema, B can progress while C waits. If B then needs review
and A clears, park B and resume A even though C remains blocked. If B lands
first, check A against the new base. The previous review and checks remain in
the historical journal. A main release uses its own
[protected release poll](../tools/RELEASE_SCHEDULE.md).

Run `python3 -B -m unittest discover -s tools` to exercise concurrent
preparation, an approval hold, overlap, restart, retry exhaustion, branch drift,
decision delivery and release scheduling.
