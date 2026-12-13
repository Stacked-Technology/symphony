# Scheduling a protected release

[The scheduler](release_schedule.py) is an opt-in entrypoint for the existing
trusted release poll. It has no background process or provider credentials.
Use it in the coordinator that already owns protected releases. Keep intake,
integration batching and release observation on separate locks and budgets.

When the source branch lacks target history, the optional
[integration refresh worker](INTEGRATION_REFRESH.md) prepares the reverse
merge under the same lease and extra worker limit. Enabling release
scheduling alone leaves refresh off.

## Activation

1. Pin the scheduler, [queue policy](queue_policy.py) and
   [recovery policy](RELEASE_RECOVERY.md) together, outside worker checkouts.
   Give one trusted coordinator a private persistent directory. Every caller
   for the same repository and target must use the same directory.
2. Configure the adapter for one repository and exact source and target
   branches. Start with scheduling disabled. Verify its read-only assessment,
   pending release operations, protected checks, permissions, owner receipts
   and blocking decisions before enabling it. Keep all settings and records
   private.
3. Call `tick` under the existing release lease. Use the existing supervisor's
   clock, with a poll shorter than the window. Enable scheduling explicitly
   after verifying the adapter. Put live provider reads inside the callbacks
   so skipped polls, backoff and exhausted targets do not repeat those reads.
   An example operator configuration follows.

```json
{
  "enabled": true,
  "repository": "example/project",
  "source": "integration",
  "target": "main",
  "interval_seconds": 3600,
  "release_assistant": true,
  "window": {"start": "22:00", "end": "02:00"}
}
```

The first eligible poll is due immediately. The positive integer interval
applies between new snapshots, including empty polls. Omit the window for
all-day operation. Windows use UTC, include the start minute and exclude
the end minute. They may span midnight. Equal boundaries disable writes.
During a window the coordinator can keep progressing the same snapshot on
each poll. Outside it only a known PR can be observed. Recheck
`in_window(current_config, now)` and all release gates at every write.

```python
from release_schedule import tick

status = tick(config, private_directory, now=utc_epoch_seconds,
              capture=capture, advance=advance, observe=observe,
              assist=prepare_checklist, handoff=investigate_failure,
              decision=record_owner_decision)
```

## Trusted callback contract

- `capture()` resolves both live refs and the exact candidate tree. Return
  `integration` (source SHA), `main` (target SHA), `tree`, `count` of changed
  files, `contains_main`, `held` and `reviewed`. The field names follow
  `queue_policy.release_action` for any configured branches. Include
  `conflict`, `excluded_changes`, `occupied` or `already_released` when
  applicable. Unknown or incomplete data must fail closed. Derive review
  and hold status from the current exact owner decision. Supply existing
  `pr`, `admitted`, `checks`, `review_current`, `protection` and
  `tested_tree` evidence when available. An explicit `owned: false` on
  either a capture or a PR observation blocks advancement even for a
  previously accepted PR. A newly presented PR requires `owned: true`.
- `advance(snapshot, action)` calls the same protected coordinator used for
  an ordinary release. Verify the configured repository, live refs, tree,
  current hold, exact approval and exclusive admission slot again. Keep the
  required CI, PR review, tested merge tree, branch protection and conditional
  merge. An action is advisory. Only the independent gates can authorize
  writes. Return an `action` string, optional owned `pr` number, `run` and
  stable `decision` ID. Use `owned: false` for unrelated PRs. Return
  `clear: true` alongside a stale or unowned result only when the adapter has
  ruled out pending effects and no PR has been adopted.
- `observe(snapshot, pr)` reads the exact owned PR. Return its integer `pr`
  and `state` of `pending`, `held`, `failed`, `retired`, `merged` or `delivered`.
  Verify the repository, branches, actor, protected merge operation and
  provider commit. For a merge return its SHA as `merge`, ordered `parents`
  of target and source, and the exact `tree`. Missing deployment evidence
  keeps the snapshot under observation. Only authenticated evidence for
  every required component may produce `delivered` with
  `delivery = {"merge": merge, "verified": True}`. For a proven release with
  no applicable deployment use `merged` and
  `delivery = {"merge": merge, "applicable": False}`. Never infer delivery
  from green CI. Keep [issue evidence](../docs/release-evidence.md) separate.
- `decision(snapshot, reason, pr)` can return an idempotent owner decision
  ID. Include the exact decision and evidence in a private escalation. For
  a verified failure include `failure` with `kind` of `validation` or
  `delivery`, positive `run_id` and `attempt` in the advance or observation
  result. `handoff(payload)` may run one read-only agent investigation
  for the snapshot and return a decision ID. It receives only identifiers,
  hashes and the failure kind. Give it no release authority, credentials or
  ability to clear a hold. Any resulting scoped repair must go back through
  normal implementation, integration, review and validation.

## One extra release assistant

Set `release_assistant` to the boolean `true` and supply `assist(payload)`
to prepare a checklist for an eligible snapshot before the first publication.
The option defaults to off. Use the same private directory for targets
sharing one assistant. Routine preparation and failure investigation share
one nonblocking file lock there. Neither consumes an implementation slot.
Four implementers can keep working during a release assessment.

The scheduler passes only `repository`, `source`, `target`, `head`, `base`,
`tree`, `count` and the boolean `reviewed`. It skips empty, held, occupied,
restricted, conflicting, behind and already active candidates. An unreviewed
snapshot may get a checklist but still needs independent review. A later
approval of the same revisions reuses the assessment.

Run the callbacks synchronously with a bounded timeout. Recheck live refs,
the current window and holds before launching. Keep the agent read-only
and credential-free. Finish or stop it before returning so the lock covers
its full lifetime. Use a private store for the checklist and return its
lowercase SHA-256 digest. The tick exposes `assistant.state` as `assessed`
with a receipt, `busy`, `unavailable` or `reserved` for an unconfirmed
attempt. A busy assistant never delays another target. A lost response
cannot trigger another launch for the same snapshot. Check the private
record before assuming any work finished.

Assistant output never influences approval, publication, checks or merge.
The protected coordinator revalidates all gates at each write. The PR and
any verified merge are saved before failure triage so interruption cannot
orphan a release.

## Restart and recovery

The returned status includes `action` and, when known, `next_due`, `snapshot`,
`pr`, `run`, `decision` and `merge`. Each repository and target has a
nonblocking lease and durable state. An active snapshot is recorded before
calling the publisher. The same key survives restart. The first publication
can leave a branch without a PR. In that case `reconcile` must read the
provider and the publisher's durable per-operation reservations. Follow
[the recovery procedure](RELEASE_RECOVERY.md) before any further write.
A missing response never proves the operation was unsent.

A newer source or target alone cannot replace an active release. A trusted
observer can return `state: retired` only after authenticating the original
PR, preserving its work, verifying closure without merge and ruling out
pending checks, admissions, writes and other release PRs. Bind the observation
to the exact `repository`, `source`, `target`, `pr`, `base`, `head` and `tree`.
Return `verified` and `closed` as true, and `merged`, `occupied` and `pending`
as false. A fresh capture must also confirm a changed source or target and
a clear hold. The scheduler records the retirement, frees the target and
waits for a subsequent due tick. The retired snapshot cannot be republished.
A previously verified merge stays under delivery observation.

After two read retries with 60 and 300 second backoffs the target pauses
for an operator. Closing the window or observing a pending PR outside it
does not replenish the retry budget. Outside the window the poll omits
`next_due` instead of advertising an expired deadline. Keep using the
supervisor clock. The scheduler commits the hold before
asking for an owner decision. A callback exception returns
`decision_unavailable: true` without recording error text. After a crash,
an exhausted target can have no decision ID. Route the recorded hold for
review without replaying the provider operation. If the first snapshot never
resolved, report the repository and target without claiming a revision.

Under the same exclusive lease, verify provider state,
the pending PR, reservations and any applied changes before clearing
`errors`, `retry_at` and `blocked` in the target record. Preserve all active
identity, completion and triage records. If ownership or drift remains
uncertain, keep the hold. Disable scheduling to roll back and retain every
journal and post-merge observer. Never start a second publisher.

Run `python3 -B -m unittest discover -s tools -p test_release_schedule.py`
to exercise the entrypoint with isolated provider fixtures.
