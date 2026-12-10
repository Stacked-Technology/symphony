# Agent-native delivery: architecture and roadmap

This proposal extends the upstream Symphony control plane; it does not replace
Git or require a second orchestrator. Upstream keeps its role: polling the tracker,
coordinating attempts, and giving each coding agent an isolated workspace.
The fork adds optional policy and state between a completed changeset and
publication. Git remains the storage and integration engine, and GitHub remains a
durable remote and supported governance and publication surface.

## Start with one end-to-end proof

In a synthetic repository, complete two independent tasks in isolated worktrees.
Submit their exact commit IDs to the coordinator and combine them in a candidate
bound to the target branch's exact base. Run the declared validation once on the
combined result. Record the base, candidate commit/tree, constituent changesets
and validation outcome. Publish a single release PR with the same validated head
and ancestry; preserve individual task and commit attribution.

The proof must also show that a failed candidate does not publish and that a
target branch update invalidates stale evidence. Rebuild or revalidate against
the updated base before publishing. Start with deterministic Git operations and
a local test command. Do not require a cache, speculative scheduling, multiple
hosts, a new service, or an automatic production deploy to prove the flow.

## Configure delivery in `WORKFLOW.md`

Set `delivery.mode` in the YAML front matter. Omitting it preserves
`traditional_pr`.

| Mode | Worker workflow | Batch inputs |
| --- | --- | --- |
| `traditional_pr` | The workflow prompt drives the ordinary task-to-PR process. | The workflow disables batch execution. |
| `batch_pr` | The prompt can keep per-task PRs for review. | A trusted caller selects the exact commits from the task PRs and supplies them to the executor for one combined PR. |
| `local_first` | Tell workers in the prompt to leave local commits for intake without opening per-task PRs. | The required local `hooks.submit_changeset` hands off completed work. A trusted caller supplies selected commits to the executor. |

For example, enable batch PR delivery with the following front matter:

```yaml
delivery:
  mode: batch_pr
```

A trusted coordinator uses `Config.settings()` to read the validated workflow
and passes `settings.delivery.mode` to
`BatchDelivery.run(mode, request, validate, publish)`. The request contains the
absolute repository path, full target ref, exact base SHA, and at least two
distinct single-commit changesets directly based on that SHA. The validator
receives the detached checkout and candidate SHA. The publisher receives the
exact validated candidate and must enforce the expected base when proposing it.
For `traditional_pr`, the workflow-aware entry point returns
`{:error, :batch_delivery_disabled}`. Existing callers can still invoke the
explicit `BatchDelivery.run(request, validate, publish)` API directly.

The operator owns scheduling, commit selection, the validation and publication
adapters, and any durable intake. The Markdown body still supplies the agent
prompt. Symphony rejects invalid configurations at startup and retains its last
valid workflow when a reload fails.

## Run the opt-in operator coordinator

The delivery coordinator runs in the Symphony process. The consuming
operator configures one coordinator for a repository and target branch;
ordinary workers continue using the existing workflow. Leaving the operator
configuration unset preserves the upstream lifecycle and does not publish
or merge anything.

Keep the operator checkout, candidate namespace, journals, launcher, and
credentials outside worker-controlled workspaces. Worker hooks submit only
changesets. The trusted launcher owns durable intake, validation and review
evidence, admission policy, and the completed-work record. It cannot treat a
worker's exit status, remembered CI result, or unchecked boolean as merge
authority. The operator's GitHub CLI uses its normal repository permissions
and honors GitHub's required checks and review rules. Use a strictly protected
target and an immutable namespace for candidate refs; this mode does not
install or bypass branch rules.

The coordinator prepares the exact Git candidate before validation, then
commits one durable publication intent. It creates a draft only after local
validation. The next coordinator ticks observe that draft, move it to ready,
request admission, and wait for exact check and review evidence before
merging. Expensive PR workflows must be gated by admission outside the
runner, including on draft-opened and ready-for-review events. An uncertain
write is reconciled by observation, never repeated just because a command
timed out. Completion requires the actual merged commit to match the
validated source, not simply a successful merge response. Until the outcome
is known, the pending batch blocks publication of another batch.

| Launcher operation | Required behavior |
| --- | --- |
| `delivery_load` | Return a bounded scoped snapshot or the durable pending intent. |
| `delivery_validate` / `delivery_failure` | Return exact attached validation evidence or record routing for the rejected changesets. |
| `delivery_claim` / `delivery_finish` | Atomically claim one intent; record its exact draft without marking the changesets delivered. |
| `delivery_reconcile` | Read only; return the existing exact PR, not permission to create another one. |
| `progress_next` / `progress_finish` | Return the exact pending PR, then retire its workload only after confirmed merge. |
| `progress_policy` / `progress_claim` | Check trusted policy and record single-use readiness or admission attempts. |
| `progress_request_admission` / `progress_admission` / `progress_review` | Request scoped admission and return independently verified exact admission and review evidence. |

A consuming repository can choose any supported, literal target branch.
Automatic integration grants no authority to publish or deploy other
branches. Leave production release and rollback behind the consuming
repository's established controls.

### Run affected checks and isolate a failing batch

You can opt in to managed local validation on the operator runtime. It uses
the consuming repository's trusted component and suite configuration and
runs checks on the exact combined Git candidate. Do not accept a partial
test selection as a passing release receipt: cases outside the configured
managed validation plan should hold or use the existing operator validation
path. Run candidate-code tests only in a separately isolated execution
environment without publisher credentials.

With failure isolation also enabled, a conclusive test failure can trigger
bounded split checks. The coordinator records which exact changesets failed
alone or in combination before publishing a freshly validated passing
subset. The configured failure sink must durably deliver the reference to
the responsible worker and exclude known failures from subsequent intake;
an unavailable check is not a failed changeset. Batches with dependencies
between their members hold rather than testing a change without its required
prerequisite. This does not automatically resolve Git conflicts or rebase
stale changes.

### Recover an already published batch with unattributed failures

The scheduled delivery loop reads the operator's `progress_admission`
attestation for each exact published candidate. Teach that observer to return
the candidate with `status: failed`, `kind: unattributed`, `run_id`, and
`attempt` only for a verified terminal check failure (including failures
across multiple suites). Do not return it for an unavailable, pending, or
canceled run. The existing admission observer must verify its durable
admission, the exact candidate, the current run attempt, and complete scoped
check evidence before responding.

Symphony keeps the active batch and records a local recovery request.
Optionally register `progress_recovery`
on the trusted launcher to enqueue one diagnosis request in an existing
worker queue. Deduplicate by `request_id` and only acknowledge the exact
request after it is durable; interrupted handoffs can repeat the same ID.
The journal allows three attempts with cooldowns of 15 and then 60 seconds,
including across restarts. The loop distinguishes `batch_recovery_recorded`
(no adapter), `batch_recovery_waiting` (not acknowledged), and
`batch_recovery_handed_off`. For `batch_recovery_exhausted`, inspect the
exact request and check the worker queue by its ID before any manual handoff.
Use `ReleaseMergeJournal.lookup_recovery/3` to retrieve that ID. An
acknowledgement is not a CI result or permission to merge. The worker does
not get the launcher, credentials, raw logs, or release authority. No worker
is started by default.

Do not identify a culprit from file paths or rerun an unchanged failed
batch. Reuse an existing exact isolated-validation path for independent
work, or let the ordinary stale recovery rebuild after a genuine target
branch advance. If neither can safely proceed, keep the original intent
held until the operator has verified a safe recovery.

## Verify publication before deployment

### Prove the GitHub publisher

1. Run the synthetic publisher and coordinator tests before activation.

   ```sh
   cd elixir
   mix test test/release_coordinator_test.exs test/github_release_publisher_test.exs
   ```

2. In a public synthetic fixture, use a separate repository-scoped publishing
   identity with Pull requests write and read access to source. The identity
   has no branch protection bypass. Keep the transport and its authentication
   in the trusted runtime and out of `WORKFLOW.md`, workers, and public proof
   records. Keep the production checks and review model represented by normal
   required checks and reviews on the fixture target.
3. Have the trusted candidate integrator prepare a protected same-repository
   ref at `<candidate_namespace>/<full head SHA>` with the validated commit,
   and keep that ref immutable through review. If admission validated a PR,
   use a separate release ref at the same commit. Supply a guard that prevents
   every writer from moving the base and candidate refs during acceptance,
   including any in-flight request after a timeout. GitHub PR creation takes
   refs and offers no expected-SHA precondition. A controlled fixture can use
   an operator-managed freeze enforced for all writers. A failed or uncertain
   freeze holds publication. Keep the single owner's durable journal across
   retries and restarts.
4. Request publication with the exact trusted receipt. Record the fixture PR,
   actor ID, application commit, target, base, head, tree, and the result of
   normal checks and review. Repeat with the same snapshot and verify the
   original PR is returned with no second POST. Simulate a lost response and
   verify reconciliation across restart. With stale base, stale head, and
   mismatched evidence, verify zero POSTs. A previously claimed attempt with
   no visible PR stays on hold for investigation. Preserve its journal entry.
5. After the real fixture proof and normal review, hand the cutover owner the
   exact approved release ref, commit, tree, validation evidence, and macOS
   artifact digest alongside the previous known-good release and digest. The
   owner records the current runtime and rollback configuration, stops the old
   runtime before starting its replacement, and checks that exactly one runtime
   is healthy. If verification fails, the owner stops the replacement and
   restores the prior runtime and configuration, then verifies the single
   restored runtime. The fixture proof ends at handoff.

## Optional local worker submission

To connect a local worker to an operator-owned changeset intake, add the
following to the consuming project's trusted workflow:

```yaml
delivery:
  mode: local_first
hooks:
  submit_changeset: /absolute/operator-owned/path/submit-changeset
```

`local_first` requires a nonblank hook and local workers (`worker.ssh_hosts`
must be empty). Existing workflows that declare only the hook continue to
submit. Symphony captures the hook at attempt startup and invokes it after a
normally completed local agent run and before cleanup. It runs from the issue
workspace. `SYMPHONY_ISSUE_ID` and `SYMPHONY_ISSUE_IDENTIFIER` hold the exact tracker
identity. It runs through a non-login system shell with a clean environment
and a fixed system PATH; use absolute paths for other operator-installed
tools. SSH workers are not supported by this initial intake hook.

A successful agent run is only a signal to inspect the workspace, not proof
that the task or its validation is complete. The trusted executable must
independently verify eligibility, the exact base and commit, and the required
local checks before preserving the Git objects and their receipt in a durable
operator-owned queue. It must be idempotent for the same submission, and return
success both for a committed receipt and for an intentionally unsubmitted
workspace. A failure or timeout fails the attempt while still running its
ordinary cleanup. Never let a candidate-supplied executable select submission
policy, access release credentials, or publish a PR directly. The hook does
not itself batch, admit GitHub checks, merge, or update the tracker.

## Proposed control plane

- **Admission:** Coordinate ordering before expensive validation, not in a
  billed runner. Admission binds a candidate to the exact head, base, and
  applicable validation policy. A newer head or incompatible base requires
  reevaluation. Tests and release policies belong to the consuming repository.
- **Delivery modes:** Keep ordinary task-to-PR behavior as the default. Opt-in
  batch PR mode publishes several compatible changes as one PR. Opt-in local-first
  mode accepts local Git commits in isolated worktrees and publishes a validated
  candidate without intermediate PRs.
- **Integration:** Keep a durable changeset queue and immutable candidates in
  one logical control plane. Use overlap and dependencies to inform ordering,
  not to block all parallel work. Add priorities, recovery, and speculation only
  when exact-input validation and invalidation are proven.
- **Validation:** Begin with repository-supplied commands. Add failure isolation
  and selective reuse separately. Reuse only identical validated inputs, including
  relevant dependencies, toolchain, architecture, environment, and policy. A
  developer-agent claim or cache entry is not trusted release evidence.
- **Publication:** Use a trusted release identity separate from coding agents.
  Preserve branch protection, required checks, and review rules. Bind evidence
  and artifact digests to the published source snapshot. Production credentials,
  deployment hooks, permissions, and rollback policy are consuming-repository
  concerns, not requirements of this fork's CI.

## Phase 4 failure isolation prototype

`SymphonyElixir.BatchIsolation.run/3` takes distinct changeset IDs in integration
order, a validator for an exact ordered list on a fixed base, and a validation
budget. When a batch fails, the prototype splits it in half and tries the earlier
half first. Each trial includes the changes already retained. A failing singleton
is checked alone when it first failed alongside other changes. If it passes
alone, the result records the earlier changes it failed with and defers it.

The prototype makes a fresh validation call for the final ordered combination,
even when the same combination passed during isolation. Every validator call
uses the budget. A run with `n` changesets makes at most `2n - 1` split checks,
`n - 1` additional singleton checks, and one final check. Needing additional
checks beyond the budget or failing the final check yields no candidate. The
synthetic test matrix covers a bad singleton, an interaction across the two
halves, and a final rerun that fails after the same combination previously passed.

## Limits of the first version

Do not publish implementation details, credentials, configuration, logs,
artifacts, or benchmarks from private consuming projects. Public CI runs on
standard GitHub-hosted runners with synthetic inputs and no access to private
workers, stores, or deploy credentials. Treat PR-supplied code and artifacts
as untrusted until they pass the configured trusted validation path. Never run
an untrusted PR with private release credentials. Do not publish speed or
cost claims until matched measurements show a result.

## Syncing from upstream

Keep `openai/symphony` as the upstream remote. Sync from upstream `main` into a
dedicated branch and open a reviewed PR against the fork's `main`. Note the exact
upstream commit and any conflict resolutions or behavior changes. Run ordinary
hosted CI and any compatibility checks applicable to the diff. Do not force-push
`main` or replace history. Retain the upstream Apache 2.0 license, notices,
and attribution, and keep additions opt-in rather than making consuming
workflows adopt fork-specific defaults.

## Phases

| Phase | Deliverable |
| --- | --- |
| [0](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+0%22) | Public fork, upstream sync, and isolated CI |
| [1](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+1%22) | Configurable, equivalent admission |
| [2](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+2%22) | Compatible traditional, batched, and local-first modes |
| [3](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+3%22) | Native candidate integration and recovery |
| [4](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+4%22) | Failure isolation and exact revalidation |
| [5](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+5%22) | Incremental validation and cache trust |
| [6](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+6%22) | Pluggable distributed execution |
| [7](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+7%22) | Trusted release, artifact promotion, and rollback |
| [8](https://github.com/Stacked-Technology/symphony/issues?q=milestone%3A%22Phase+8%22) | Matched benchmarks and controlled adoption |
