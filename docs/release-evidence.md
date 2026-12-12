# Verify delivery before completing an issue

Use [release_evidence.py](../tools/release_evidence.py) in the trusted
operator alongside [queue policy](queue-policy.md). Keep the provider,
credentials, reviewer identities and receipts outside issue workspaces.
A merge review uses the existing merge path.

For a production or live review, provide an ordered, unique list of required
components in `release_scope`. Match the current tracker state, issue ID,
scope digest, repository, target branch, exact member and claim interval
to an independently reviewed set of criteria. Supply the verified protected
merge as `proof` and the released revision as `source`.

`bind_release(review, proof, source, resolve=..., covers=..., validate=...)`
requires trusted callbacks.

1. `covers(proof, source, review)` verifies the protected merge is included
   in the released source and its reviewed effects are still present.
   Recheck the current release and refuse a superseding rollback.
2. `resolve(source, component)` obtains one authenticated deployment for
   that revision and component. Check the repository, approved workflow,
   exact run and attempt, required jobs, release environment, signer or
   authenticated publisher, artifact identity and actual applied changes.
   If the provider uses ZIP receipts, `artifact_json` checks the archive
   against a provider-supplied SHA-256 digest before reading one JSON object.
   Cap downloads before reading them into memory.
3. Return a record with `repository`, `source`, `component`, `outcome` set
   to `applied`, positive integer `run`, `attempt` and `artifact` identifiers,
   and the archive `digest` prefixed with `sha256:`. A no-op, failed check,
   ambiguous deployment, missing receipt or rolled-back change stays open.
4. For live requirements, `validate(message)` authenticates independent
   validation of those criteria on that release. Verify the exact message
   bytes with the trusted validator. A changed attempt, criterion or issue
   interval invalidates the evidence. This step performs no production probes.

On a missing result or provider error, leave the issue open. Otherwise add
the result as `proof["release"]` and call `eligible_done` after checking the
tracker again. A record supplied by a worker cannot authorize completion.
Cache verified artifacts by immutable identity and digest. Recheck changing
branch, deployment, validation and tracker facts before any write.
