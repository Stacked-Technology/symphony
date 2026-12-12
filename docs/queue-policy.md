# Queue policy adapter

The Python standard library module [queue_policy](../tools/queue_policy.py)
provides decisions for a trusted local operator. The service never runs it
from an issue checkout. Pin it with the operator executable. Keep credentials,
policy, mutable receipts and deployments outside the source tree.

## Reconcile before dispatch

On each full poll, union active sessions with all held worker locks. Call
`schedule(items, capacity, occupied)` using stable provider IDs. Supply a
reviewed work group for shared files or resources, a positive actionable
decision, dependency readback, priority, fast flag and creation time.
Within a priority, fast work sorts ahead of older unlabelled work. Higher
priority still wins. The fast flag cannot override holds or dependencies.
Use `hold` for a submitted change, approval, pending release, incomplete
discovery or external owner. An unclassified item cannot fill a vacancy.
Use [direct discovery scopes](queue-discovery.md#dispatch-and-recovery)
for current Todo and verified resumable claims first. Promote only returned
Backlog IDs after rereading project, ID, revision, state, labels, assignee and
dependencies. Reconcile uncertain writes before retrying. A retry for one
issue cannot authorize promotions.

When discovery has a current Todo that the coordinator has yet to observe,
set `awaiting_snapshot=True` for that poll. Continue to send genuine leases,
retries and submission reservations separately. Visible Todo and repair work
retain their normal priority order. A higher-ranked unseen Todo protects
only its direct conflicts. An overlapping second reservation cannot spread
that hold to unrelated work. Each independent unseen Todo accounts for
at most one remaining vacancy before Backlog promotion. It cannot cause
a worker launch or a readback callback. Remove the flag only on a new
coordinator observation and apply the usual checks.

On a full poll pass timer-owned IDs as `retrying=` alongside the observed
items. Include their groups and direct `resources` even when a card is
filtered out. A retry protects its scope while leaving the slot free. Pass
stable case-insensitive resource tokens for each file and companion test.
Compute shared tokens per item. Joining the entire catalog transitively
would let an unselected item block independent work. Set `reserve_scope=True`
for retained claims and submissions until the owner verifies release. Include
a specific hold for display. Ordinary unselected holds reserve nothing.

Use `prepare_dispatch` to recheck the ranked selection. The readback and
promotion callbacks each run at most once per selected ID. Return `True`
for confirmed success, `False` only for a proven pre-write skip, and `None`
for missing observations, budget limits or an ambiguous result. Keep
`pending` separate from starts. Record a promotion intent durably before
writing, then reconcile it against the tracker before any retry. Bound
per-poll reads, persist `readback_delay` by issue and revision on failed
reads, and exclude those rows until due. Delayed reads confer no authority.
A new revision always needs fresh evaluation.

Report `wait_details` per issue using trusted reason codes, excluding
active or selected work. Count only the first reason per issue in totals.
Before calling `implementation_count`, the adapter must establish a
current claim interval, exclusive lease, live process, recent activity
and concrete changes from that session. Mark only those rows with
`active_implementation=True`. The function clears flags for duplicate
issues or processes and unverified runtime pins. A launch request, an
idle process and a dirty checkout alone provide no implementation proof.

A claim is resumable only within its original state interval, with its
original assignee and workspace and no live worker or pending submission.
Hold an exclusive lock through the worker lifetime. Persist the submission
before releasing the slot. Keep dirty files and commits on restart. Treat
reported completion as a handoff to the trusted intake hook.

## Isolate validation and releases

Call `independent_batches` on eligible, approved commits at one base. Prepare
separate plans even while one admission is busy. Keep failed commits and
diagnostics in a private journal. Never reuse a test result across a change
to the candidate, base, tree, required workflow or runner policy.

For a verified failure, bind repository, stage, PR or batch, revision, run,
attempt and failure time. Use `act_once` with a private outbox and a trusted
dispatcher. A transient failure waits 60 then 300 seconds. Count retries
across attempts and stop after two. A code failure needs one identified
owner and concrete acceptance criteria. The repair key survives a new run
of the same head. Reconcile a lost response with the provider. Continue
independent plans while a repair, diagnosis or decision waits. Revalidate
a repaired revision through ordinary admission.

`release_action` selects the next step for one reviewed integration snapshot.
The adapter verifies the protected base, current PR, admission, required
checks, review, tested tree, lane ownership and merge result. Never mutate
a protected ref directly. Consume authenticated deployment receipts for
the exact merged revision and component scope. A conflicting refresh or
excluded change needs an owner decision.

## Returning a failed submission to implementation

1. Authenticate a terminal code failure against the original pull request,
   base, tested tree, head, run and attempt. Pass the complete attempt jobs
   and every journal member with its changed paths to `identify_repair`.
   A rule maps an exact job and step pair to path prefixes and trusted
   acceptance instructions. Use separate names for the job running tests
   and the job reporting the aggregate result. Set `require_summary=True`
   for a workflow requiring one failed aggregate step from `summaries`.
   The aggregate cannot itself identify a repair. A renamed step, incomplete
   attempt, another failing check or ambiguous ownership leaves the batch in
   diagnosis. Replay representative attempt data when a workflow changes.
   Supply `approved_paths` on a member to constrain its affected files to
   an exact reviewed list. The result records the job name, job ID, step
   and matching paths. Keep provider logs out of prompts.
2. Verify the failed member against the original submission using
   `verified_refresh`. Supply a restricted Git reader and private arrival
   receipts. Reject any exception. Each two-parent refresh must replay
   exactly, including a final tree comparison with the original source.
   Only repair preparation can exempt the failed tip from quarantine.
   Keep that commit and its prior branch available for recovery.
3. Bind the result to the original `source`, stable `tracker_id` and claim
   `interval`. Set `lineage_verified` only after verification. Use `act_once`
   to persist one private request per failure and issue. On restart reconcile
   the saved payload against pending requests and claims before dispatching.
4. Use `submission_hold` alongside existing scope, ownership, dependency and
   lease checks. A verified repair releases only its own submission hold.
   Recheck the claim interval with the tracker. Under the exclusive worker
   lease persist the nonempty result of `claim_repair` before starting a
   repair turn. A lost response, changed submission or repeated failure of
   the same revision cannot authorize another worker. After two distinct
   repairs in one claim interval require diagnosis.
5. Start from the preserved member in a clean workspace. Leave dirty work
   intact and report the conflict. A replacement must retain its failed
   parent and pass normal intake, review, CI and protected admission.
   Never count repair dispatch as acceptance or release evidence.

If a dependency reopens, call `repair_scope` with the current approved
scope, original failure, submission, claim and configured active state.
Persist its digest and pass it back as `previous` on subsequent polls.
While pending, retain the existing retry count and wait for fresh local
discovery without starting a worker or retrying CI. Keep an unavailable
snapshot on hold. A different scope, claim, failure or submission, or
any other hold requires reconciliation. When the dependency clears,
repeat diagnosis and all authorization checks. Check the binding again
inside the lease before handing off the request. Reserve the `scope/`
prefix for temporary group names from `overlap_groups`. A change of
group leader alone leaves the binding intact. Always check live overlap
independently of this digest.

## Before a pull request exists

For a submitted change that cannot refresh onto the current target, call
`conflict_repair` with the exact arrival receipt, current target revision
and operator-approved paths. Use a trusted object store. The Git probe
must return a real merge conflict with a complete list of paths. A clean
merge, command failure, unreviewed file or divergent base cannot trigger
a repair. Preserve the original checkout and conflict evidence. Never
publish the tree Git emits for a conflicted merge.

Reserve the repair using `act_once`. Its identity is the submitted source.
Advancing the target cannot spend another worker on that source. Supply
`current_base` to both `submission_hold` and `claim_repair`. If the
target moves before dispatch, recompute the conflict and reconcile the
existing intent. Keep the previous submission until a verified replacement
descends from it. Apply the ordinary admission and release policy.

If a claimed repair stops for an operator question, first verify the
worker has exited and its workspace is preserved. A trusted decision
must carry the exact blocker ID, issue and tracker IDs, claim and request
digests, and the SHA-256 of the reviewed workflow. Use `resolved_blocker`
during selection and under the lease. Persist the returned blocker ID
as `continued_after` on the same claim before continuing. This records a
single operator resolution without deleting the earlier intent or resetting
the repair count. Keep unreviewed or changed requests on hold.

## Completion evidence

Establish the complete set of intended PRs first. Call `verified_pull_set`
with the owner’s `expected` pins and separate provider-verified `proofs`.
Each pin identifies a branch, optionally a PR number and reviewed changeset.
One `{"batch": true}` entry can discover a remaining verified batch. Bind
that member independently to this issue and its intake record. Each proof
must include the PR number, source branch, head, base, exact member and
merge revision. A batch branch must match its admitted head. An explicitly
empty `accepted_merges` list blocks completion. Otherwise a supplied list
must identify every verified merge exactly. When the scope includes closing
superseded PRs, pass both the required numbers in `covered` and independently
verified dispositions in `cleaned`. Each closure needs evidence of obsolete
or preserved work. The helper never closes a PR or verifies provider data.

For a submitted change, capture `completion_binding` from the trusted
assignment, latest submission, current repair (or `None`), confirmed claim
and tracker interval. Include the digest and the submitted source head and
base in the independent review. A later submission invalidates that review
even if the tracker interval and issue text stay the same. Verify that the
reviewed member is the exact submitted change or an authenticated refresh
of that source. Authenticate the repair and its ancestry separately.

Repeat the binding check against current records after reading the tracker,
immediately before the transition. Pass that new digest on the issue as
`completion_binding` to `eligible_done`. A missing or replaced acceptance,
unresolved hold, renewed lease, changed repair or changed set of required
PRs must stop the write. Preserve superseded receipts for audit. A digest
only detects drift. It grants no permission to change the tracker.

Pass `eligible_done` an issue ID, repository, current interval and digest of
the acceptance scope. A trusted reviewer binds each criterion to evidence
for the reviewed member and required target. Verify native batch membership,
merge ancestry and exact issue attribution independently. A release or live
requirement additionally binds the applied scope and merge to authenticated
receipts. Check the issue again before changing state. Keep ambiguous
historical matches open. Never derive acceptance from a title or worker text.

Run `python3 -m unittest discover -s tools` and `make -C elixir all`.


## Changes requested before CI

Use `review_repair` when an independent reviewer finds a defect on a
submitted member. The adapter must authenticate an actionable request
for changes, bind it to the issue ID, claim interval, repository, stage,
base, head and tree, and supply the finding ID, requested paths and
acceptance criteria. Keep the original review private. Never derive it
from a worker report, PR title, untrusted comment or a successful check.

Pass a trusted Git reader that preserves NUL separators and raises on
failure. All requested paths must be on the operator's allowlist. By
default every requested path must also appear in the submitted diff.

When a focused regression is missing, the adapter may pass an independent
set of approved test paths as `approved_test_paths`. Authenticate the
specific source and test pairing against the original scope first. Require
a finding on a changed source line, a concrete test criterion, exactly
`paths=[source, test]` and `companion_test=test`. The entire diff must be
in scope and contain none of the approved tests. Never construct the test
inventory from the finding. A missing regression still blocks acceptance.
Review the corrected submission again, including its test results.

Recheck that the issue is still eligible, the path permissions still
match, the source is unmerged and no admission or worker owns it. Persist the
request with `act_once` and supply an independent, current read of the
authenticated record as `current_review` to `submission_hold` and
`claim_repair`. Withdrawal, changed evidence or a conflicting owner
stops dispatch. Reconcile an existing intent before retrying.

A review repair shares the per-source reservation and per-claim limit
with other repairs. Retain the original member, validate the correction
and submit it to normal protected admission. Review evidence cannot
substitute for a CI attempt, acceptance evidence or release authorization.

## Changes requested after a batch has entered review

The trusted adapter may retire an exact, unmerged candidate and preserve
its sole member for a scoped correction. Authenticate the reviewer, current
request, batch revision and member ancestry independently. Record the
candidate, original submission, member, claim interval and run as for a
failed submission. Use `kind="changes_requested"` and a `review` containing
the submission SHA in `source`, numeric review `ids`, changed `paths`, the
subset of `confirmed_paths` under review, `requires_owner=False` and the
SHA-256 `digest` of the active reviews and their inline comments. An edited
comment invalidates a saved assessment even when its ID and path stay fixed.
Do not infer a failed job from a review or send untrusted comments to
workers. Hold ambiguous ownership, unresolved approvals, stale comments and
requests without independently verified criteria.

Pass that observation as `current_review` when checking and claiming the
repair. Recheck live reviews before checkout. A withdrawal or change stops
dispatch. Apply the same one-time reservation, claim limit, lease, preserved
branch and protected admission requirements as for a failed batch.

## Operator integration

- [Discover and group work](queue-discovery.md) before allocating implementation slots.
- [Record attempts and review changes](recovery-ledger.md) before retrying or assigning repairs.
- [Check independent evidence](review-evidence.md) against each criterion and the exact passing test.
- [Verify release and live evidence](release-evidence.md) when the issue requires delivery beyond merge.

Include the current issue ID, repository, scope digest and continuous claim
interval in the merge proof, including for merge-only issues. A changed
scope or a reopened issue invalidates earlier acceptance.
