# Locked-ref release publisher fixture

Run the public synthetic proof from `elixir/`.

```sh
mix test test/github_release_fixture_transport_test.exs test/github_release_publisher_test.exs test/release_coordinator_test.exs --timeout 8000
```

With preseeded dependencies and sockets disabled, run the same tests directly
with ExUnit and OTP.

```sh
sh test/fixtures/github_release_publisher/run_offline.sh
```

The proof uses the concrete transport with synthetic HTTP responses at the
Mint connection boundary. It exercises the coordinator, publisher and durable
journal, checks the exact POST and evidence, and counts the requests on retry
and refusal. `locked_refs.json` is a synthetic API response.

## Reviewer handoff

Use a separate trusted runtime with an already-authorized GitHub App
installation identity scoped to the public synthetic fixture repository, if
available. It must be able to read the refs and open the PR. Keep ruleset
administration outside that identity. Use the publishing bot's numeric PR
author ID for `actor_id`. The administrator independently
supplies the exact target and candidate refs and their SHAs, the candidate tree,
and an existing repository branch ruleset ID. The candidate ref must be at
`<candidate_namespace>/<full head SHA>`. The ruleset must be active, cover
exactly those two branches, have no bypass actors, and block updates and
deletions with fetch-and-merge disabled. Keep the existing checks and reviews
in force. Keep the ruleset and both refs fixed throughout the proof and for as
long as an ambiguous POST could take effect.

In that runtime, construct the transport and preflight the readback. The
credential source is a trusted function that takes `:publication` or
`:ruleset_readback` and returns `{:ok, actor_id, token}` for the corresponding
identity or an error when it is unavailable. GitHub only reports
`bypass_actors` to a caller with write access to the ruleset. The readback
credential must come from an independently authorized identity and is used
only for the exact ruleset GET. Use existing authorization for both identities
and keep tokens out of proof records. [GitHub ruleset API](https://docs.github.com/en/rest/repos/rules?apiVersion=2022-11-28#get-a-repository-ruleset)

```elixir
alias SymphonyElixir.GitHub.ReleasePublisher
alias SymphonyElixir.GitHub.ReleasePublisher.FixtureTransport
alias SymphonyElixir.ReleaseCoordinator

{:ok, transport} =
  FixtureTransport.new(
    snapshot: %{repository: repository, target: target, base: base, head: head, tree: tree},
    candidate_namespace: candidate_namespace,
    ruleset_id: ruleset_id,
    actor_id: actor_id,
    credential_source: credential_source
  )

:ok = FixtureTransport.verify_fixture(transport)

{:ok, publisher} =
  ReleasePublisher.start_link(
    repository: repository,
    target: target,
    candidate_namespace: candidate_namespace,
    actor_id: actor_id,
    journal: absolute_durable_journal_path,
    transport: {FixtureTransport, transport}
  )

{:ok, coordinator} =
  ReleaseCoordinator.start_link(
    repository: repository,
    target: target,
    read_validation: trusted_validation_reader,
    publisher: {ReleasePublisher, publisher}
  )

candidate = %{repository: repository, target: target, base: base, head: head}
ReleaseCoordinator.publish(coordinator, admission_key, candidate, tree)
```

Stop if the preflight fails. Record the sanitized reason. In particular,
`:identity_unavailable` means the credential source could not supply a usable
token, and `:identity_mismatch` means it attested a different actor.
`:ruleset_identity_unavailable` means the credential source could not supply
the independent readback credential.
`:publishing_identity_cannot_prove_ruleset` means readback received the same
actor ID or token as publication. `:bypass_actors_not_reported` means the API
view omitted the bypass list. An HTTP status, timeout, or shape mismatch also
leaves the proof unavailable. Preserve the existing fixture and grants if the
preflight refuses.

### Operator-owned GitHub CLI option

A trusted runtime can opt into an existing signed-in local GitHub CLI account
instead of an installation token. In this mode the PR author is the configured
user. Before constructing the transport, verify the numeric identity with
`gh api --hostname github.com /user`. Set `credential_source: nil` and supply
`operator_request: fn method, path, body, remaining_ms -> ... end`. The
callback should use the same GitHub CLI account, pass arguments without a shell,
and return the status and decoded JSON. Do not print, copy, or extract the
login credential. Set a bounded subprocess deadline, disable prompts, and
clear token overrides if the workstation login is the intended identity.
Keep the callback in a trusted coordinator, not in worker workspaces.

This mode still verifies the exact ruleset, refs, source tree and admission
receipt. It relies on the operator to keep ruleset administration separate;
it does not claim a separate publishing identity. Record dispatched requests
without logging credentials or response bodies. The command may be slower
than the in-process REST transport: use a bounded caller timeout such as
`ReleaseCoordinator.publish(coordinator, admission_key, candidate, tree, 12_000)`.
If the outcome is uncertain, preserve the journal and reconcile; never retry
with a second journal. The fixture remains publication-only and does not
merge a target branch.

Attach a local telemetry counter to
`[:symphony_elixir, :github, :release_publisher, :post_attempt]` before the
first call. The counter records dispatch attempts, including ambiguous
outcomes. Record the application commit, public PR URL, actor ID, ruleset ID,
target, base, exact PR head, tree, and validation evidence reference. A
successful creation creates one PR and records one POST attempt. Repeat the
same request with the same durable journal and verify the same PR URL and
zero additional attempts.

Record CI activation separately from PR creation. For the exact PR and head,
record the check run ID from the normal `pull_request` workflow, its workflow
run ID, and whether it starts without an extra workflow-run approval. Match
the run to the PR and its head even when the job checks a synthetic merge
commit. Record any approval-required state or missing check run explicitly and
leave approvals and workflow settings in place. GitHub can put workflow runs
triggered by a `GITHUB_TOKEN`-created PR into an approval-required state.
[GitHub token workflow rules](https://docs.github.com/en/actions/concepts/security/github_token#when-github_token-triggers-workflow-runs)

For no-write negatives, submit mismatched evidence and, where matching trusted
receipts exist, stale base and stale head snapshots. Use the same immutable
fixture for these calls. Require a refusal and zero additional POST attempts
for each negative and record any unavailable receipt. The offline proof also
simulates response loss before and after creation and reconciliation across
restart. Preserve a claimed journal entry if the outcome is ambiguous.
