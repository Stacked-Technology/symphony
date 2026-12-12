# Recovering an admitted validation

Use [recovery_ledger.py](../tools/recovery_ledger.py) in the trusted coordinator alongside [queue_policy.py](../tools/queue_policy.py). Keep provider-specific job names, permissions, review roles and journals private.

1. Hold the provider lock. Check the repository, workflow, stage, current pull request, base, head, selected runner and admission journal against the authenticated run. Require a terminal attempt and a complete enumeration of jobs. An initial admission sentinel does not consume a retry.
2. Feed the attempt to `startup_failures`. Only a setup failure or an explicit job startup failure qualifies. A configured aggregate failure may accompany it. Missing evidence, mixed test failures, cancellations or a different runner require separate diagnosis.
3. Call `retry_plan` with the current journal, verified failure, current time, `queue_policy.failure_action` and the first admitted attempt number. Use the provider's finish time. Recheck the exact target and slot before dispatch. Under the same lock, durably replace the journal with the returned record **before** requesting the rerun. Keep its attempt and count during subsequent polls.
4. Reconcile a lost reply using that journal and a fresh provider read. Never replay a request while the attempt numbers disagree. The policy waits one minute before the first retry and five before the second. Budget exhaustion requires a durable handoff with the exact attempt and failed jobs. Keep independent plans eligible.
5. Before advancing a repaired change, repeat ordinary review and all required checks. A successful rerun cannot supply issue acceptance or release authority.

For a submitted change request, pass complete current reviews, inline comments, the exact head and verified changed files to `requested_changes`. Supply a trusted reviewer authorization check. Resolve each author’s latest decision by authenticated submission time. Missing times or ambiguous ordering must hold the approval gate. Store only the digest of the review and inline comments, then compare against a fresh digest before using reviewer criteria. An edited message, position, or file invalidates the prior handoff. Only a live reviewed line on the current head can narrow the repair scope. Preserve the original member, recheck current review state at dispatch, and require independent criteria before invoking a worker. Unknown actors, unscoped requests or stale comments require an owner decision. Never use raw provider comments as worker instructions.

This policy cannot authorize a production retry. For release failures, first verify the actual applied revision, scope, rollback state and deployment owner's instructions. Keep any ambiguous release held while other permitted work continues.

Run `python3 -B -m unittest discover -s tools -p test_recovery_ledger.py` to exercise startup failures, aggregate-only failures, provider drift, crash recovery, backoff limits and scoped reviews.
