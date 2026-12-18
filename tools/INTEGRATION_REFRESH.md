# Refresh integration before a protected release

Enable `integration_refresh: true` separately on a repository with an
[enabled release schedule](RELEASE_SCHEDULE.md). Pin both
[integration_refresh.py](integration_refresh.py) and
[refresh_worker.py](refresh_worker.py) beside the scheduler. The existing
trusted poll can call this after a behind assessment and while reconciling
its request. Use the same private store and release lease. No extra timer
or service is needed.

```python
from integration_refresh import tick

status = tick(config, store, now=utc_seconds, capture=capture, owner=owner,
              mirror=absolute_object_source, name=bot_name, email=bot_email,
              review=read_review, enqueue=offer_to_protected_integration,
              landing=read_integration_receipt)
```

The release source is the refresh target, called integration here. The
release target is the upstream, called main. The scheduler window applies.
A main publication hold can permit isolated local preparation when policy
allows. Omit the review and enqueue callbacks for preparation only. A
hold on preparation must prevent the call entirely. Omit the opt-in to
disable further refresh work without erasing a request.

## Coordinator contract

- `capture()` returns the same fresh protected refs, ancestry and tree as
  the release scheduler. Check ancestry even when the file count is zero.
  An ancestry-only merge needs the same review and required checks. Never
  add a marker file or relax an empty-diff policy to force a PR.
- `owner(snapshot)` checks open PRs, pending topics and local claims,
  including manual work. Return `None` only for a complete, clear inventory.
  Otherwise return a short safe owner reference. Raise on incomplete reads.
  Capture both refs again after this check. Use a local Git object source
  with both histories available. The worker copies reachable objects into
  a detached checkout with hooks and Git transports disabled.
- The request contains `repository`, `target`, `upstream`, `base` (integration
  tip), `source` (main tip), `head`, `tree` and a stable `key`. The local
  commit has parents `[base, source]`. Return the entire exact request plus
  `approved=True` from `review(request)` only after independent scope review.
  Otherwise keep the request with the owner for a decision.
- `enqueue(request, checkout)` hands off once to the existing protected
  integration queue and returns the request with `accepted=True`. Reserve
  by key. Under the shared admission lock recheck both tips, ownership,
  holds, workflow approvals and window immediately before each write.
  Publish only to a fresh topic. Use the normal reviewed PR with every
  required runner, check and protection, then a protected merge bound to
  the expected head. Never force push, write directly to integration,
  self-approve, reuse stale results or take over another owner's slot.
- `landing(request, snapshot)` reads authenticated broker and provider
  evidence. Return the request with `pending=True` and `pr` for an exact
  pending PR. For a merge return the request with `pr`, `merge`, ordered
  `parents` of `[base, head]`, and `verified`, `reviewed` and `checks` all
  true after verifying the protected PR, tested tree and actual merge tree.
  If integration already moved on, also prove the merge is its ancestor
  and return that newer SHA as `verified_descendant`. Return `None` for
  no matching receipt. An integrated result includes a fresh assessment.
  Let the regular schedule reevaluate it under existing holds and cadence.
  No release, deployment or delivery evidence follows from a refresh.

## Owner-reviewed conflicts

Conflicts remain on hold by default. A trusted coordinator can supply
an optional `resolution(claim)` reader to `tick`. Under the release lease,
the scope owner must review every saved path and leave the resolved
two-parent commit detached in the same private `work/` checkout. Preserve
the reservation and `conflicts.json`. Never use the unresolved tree as a
candidate. The worker checks that the resolved tree differs from Git's
automatic result at exactly the conflicted paths and rejects new text
conflict markers. Resolutions that keep a provisional file unchanged,
including some binary or modify/delete choices, stay held. Other changes require
a separate reviewed change and a new pair of tips.

The claim contains `repository`, `target`, `upstream`, `base`, `source`,
`key`, `conflict_count` and `conflict_digest`. The digest covers the full
ordered path list using the queue policy digest. Return the exact claim
plus `head`, `tree` and `approved=True` only from an authenticated, current
scope-owner decision binding all of those values. Return `None` otherwise.
Never derive approval from a checkout, a PR description or a previous
request. Preserve the count and digest in all further receipts.

The independent `review` and protected `enqueue` callbacks are still
required. For a conflict resolution, the independent review receipt must
also include `trusted_inputs_tree` equal to the exact reviewed tree ID.
The trusted adapter supplies this field only after checking the full
candidate and conflict list against the repository's protected file rules.
Require separate authenticated coverage of any restricted workflows,
actions, admission code or other trusted inputs, including a choice to
retain the target version. Withhold the field on incomplete coverage.
Copying a request or relying on the scope owner's approval cannot establish
this evidence. Clean automatic merges retain the existing review contract.

Recheck both approvals and the verified checkout under the broker
lock alongside the ordinary gates. Keep private paths out of published
evidence. After submission use only the original request for readback.

## Recovery and privacy

The worker shares the single nonblocking assistant lease. It makes one
local attempt per repository, branch pair and pair of tips. No worker
waits on a PR. The store retains the reservation and a private
`refresh/<target digest>/state.json` journal. Under the request key, keep
`work/` and the full `conflicts.json` when present. Large conflict lists
are represented by count and digest in the journal. Route exact conflicts
privately to the scope owner. Never guess a resolution or publish logs.

A completed checkout can be verified after interruption. Keep partial
work and any uncertain submission for readback. A missing acknowledgement
requires reconciliation with the broker before another dispatch. A changed
pair can prepare independently of an unsubmitted request. A submitted
request retains ownership until verified. Read failures back off for 60
and 300 seconds, then stop. For a persistent hold, verify the exact local
and remote state and preserve these records before operator recovery.
