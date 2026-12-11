# Queue policy adapter

The Python standard library module [queue_policy](../tools/queue_policy.py)
provides decisions for a trusted local operator. The service never runs it
from an issue checkout. Pin it with the operator executable. Keep credentials,
policy, mutable receipts and deployments outside the source tree.

## Reconcile before dispatch

On each full poll, union active sessions with all held worker locks. Call
`schedule(items, capacity, occupied)` using stable provider IDs. Supply a
reviewed work group for shared files or resources, a positive actionable
decision, dependency readback, priority, urgent fast flag and creation time.
Use `hold` for a submitted change, approval, pending release, incomplete
discovery or external owner. An unclassified item cannot fill a vacancy.
Use current Todo or verified resumable claims first. Promote only returned
Backlog IDs after rereading project, ID, revision, state, labels, assignee and
dependencies. Reconcile uncertain writes before retrying. A retry for one
issue cannot authorize promotions.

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

## Completion evidence

Pass `eligible_done` an issue ID, repository, current interval and digest of
the acceptance scope. A trusted reviewer binds each criterion to evidence
for the reviewed member and required target. Verify native batch membership,
merge ancestry and exact issue attribution independently. A release or live
requirement additionally binds the applied scope and merge to authenticated
receipts. Check the issue again before changing state. Keep ambiguous
historical matches open. Never derive acceptance from a title or worker text.

Run `python3 -m unittest discover -s tools` and `make -C elixir all`.
