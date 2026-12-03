# Trusted release workflow

Run this workflow in a separate operator-controlled runtime. Keep its GitHub
release identity, journals, validation reader, artifact archive, and
deployment credentials outside coding-agent workspaces. Symphony does not start
it from `WORKFLOW.md`. Run each repository and protected target pair in its
own BEAM instance, with two distinct absolute journal paths on durable
operator-owned storage.

## Configuration

Start the tagged publisher with the repository, target, trusted actor ID,
and an adapter implementing `SymphonyElixir.GitHub.TaggedRelease.Provider`.
Start the release workflow with the same repository and target. The following
example uses modules implemented by the consuming repository.

```elixir
alias SymphonyElixir.GitHub.TaggedRelease
alias SymphonyElixir.ReleaseWorkflow

{:ok, _} =
  TaggedRelease.start_link(
    repository: "example/service",
    target: "main",
    actor_id: release_actor_id,
    journal: tag_journal_path,
    manifest_lookup: &ReleaseWorkflow.lookup/3,
    provider: {ProtectedGitHubProvider, github_context}
  )

{:ok, workflow} =
  ReleaseWorkflow.start_link(
    repository: "example/service",
    target: "main",
    journal: release_journal_path,
    read_evidence: &ApprovedBuilds.read_release/2,
    components: %{
      "api" => %{
        destination: "staging/api",
        adapter: {ApiDeployment, deployment_context}
      },
      "docs" => :record_only
    }
  )
```

A missing component policy defaults to `:record_only`. Set a destination and
adapter for each component eligible for explicit promotion and rollback. Keep
a recorded component's destination stable across restarts. A deployment
against an empty journal requires the adapter to verify that the destination
has no active artifact. The workflow holds if it sees an unmanaged deployment.

The reader takes `%{repository: repo, target: target}` and
`%{commit: commit, tree: tree}`. It returns
`{:ok, %{scope: scope, source: source, tasks: tasks, receipts: receipts}}`
after verifying the approved task attribution and all required validation
evidence for the exact merged snapshot. Tasks carry `:id` and `:commits`. Each
receipt has `:repository`, `:target`, `:source`, `:outcome` (`:passed`),
`:key` (a stable authenticated evidence reference), and `:artifacts` (a map
from component names to lowercase SHA-256 digests of archived bytes). The
reader verifies receipt authenticity, completeness, and eligibility. It
withholds evidence for revoked or uncertain validation. Repeat operations
recheck the release's original receipt keys. A validation-only
receipt can carry an empty artifact map. The release requires at least one
artifact, and receipts naming the same component must agree on its digest.

The GitHub adapter independently verifies the approved protected target, exact
commit and tree, annotated protected tag, and GitHub Release. It must establish
the write exclusion required by `TaggedRelease.Provider`. The lookup shown
above routes publication through the release workflow process for the exact
tag and manifest. Keep other workloads outside this trusted BEAM. Leave publication on hold when the adapter cannot
prove the source or protect the writes.

## Publish, promote, and roll back

1. Use `ReleaseWorkflow.publish(workflow, %{tag: tag, commit: commit, tree: tree})`
   after protected merge and validation. A successful result includes the
   manifest with task commits, validation references, artifact digests, and the
   observed annotated-tag object ID and GitHub Release ID. Publication alone
   leaves deployment untouched.
2. Use `ReleaseWorkflow.promote(workflow, manifest_id, component)` for a
   component configured to deploy. The workflow rechecks eligibility and
   fetches the archived artifact by digest. It hashes the bytes before handing
   them to the adapter. The workflow confirms success from the independently
   observed active digest, manifest, and health.
3. Call `ReleaseWorkflow.deployment_state(workflow, component)` to read the
   active revision and manifest IDs for the current and previous healthy
   artifacts. Pass those values to
   `ReleaseWorkflow.rollback(workflow, component, %{from: active_id, to: previous_id, revision: revision})`.
   All three must match the deployment journal. A retry can reuse the exact
   request. An intervening deployment changes the revision. The workflow rechecks the
   prior release's evidence, verifies the archived bytes, and confirms the
   restored digest and health. Rollback can use releases from older protected
   commits. The reader must be able to attest those historical receipts. Once
   a newer release takes effect, older releases cannot replace it by promotion.

Implement the bounded `ReleaseWorkflow.Deployment` hooks using the consuming
repository's deployment authorization controls. Archive lookup must return the
bytes for the provided SHA-256. Deploy must use those bytes, compare the
expected scoped active artifact, revision, and health at write acceptance, and
fence duplicate effects by the attempt ID. Keep the adapter's current release
identity and active artifact digest tied to the actual deployed version. Its
observer returns the configured scope, the requested attempt ID, a revision
unique to the current deployment transition, the active artifact identity, and
health. A verified empty destination has an empty health state and no active
artifact. Report `:current` with ordinary live observations. A settled
attempt reports `:not_applied` or `{:applied, revision}`, with the actual
revision the attempt put into effect. Report uncertainty when the attempt can
still take effect or the adapter cannot establish its outcome.

## Reconcile an interrupted operation

Reopen both existing journals in the same trusted scope. After a tag or release
timeout, repeat the exact publish request. The publisher can continue from
verified completed stages and holds an ambiguous claim without issuing it
again. The operator can replace an unpublished reservation after the tagged
publisher confirms it has never claimed a write for the old tag. A confirmed
publication can be read back after protected HEAD advances. A definitive
conflict blocks promotion and rollback to that release until its exact tag
and release are verified again. If the protected head advanced after an
interruption and the workflow lacks confirmation, the tagged publisher holds
the request.

Use `ReleaseWorkflow.reconcile_deployment(workflow, component)` after a
deployment timeout or restart. It reads the destination and settles the journal
without calling the deploy hook. A confirmed unchanged revision clears a
settled failed attempt and allows a later explicit retry. After an unhealthy
deployment, the operator can roll back to the last recorded healthy release
or explicitly promote a newer eligible release. A rollback also preserves
the prior deployment as a recovery target when it was observed healthy. Leave claims in place while an outcome is uncertain
or the destination revision has drifted. Preserve both journals
throughout reconciliation.
