# Symphony Elixir

This directory contains the current Elixir/OTP implementation of Symphony, based on
[`SPEC.md`](../SPEC.md) at the repository root.

> [!WARNING]
> Symphony Elixir is prototype software intended for evaluation only and is presented as-is.
> We recommend implementing your own hardened version based on `SPEC.md`.

## Screenshot

![Symphony Elixir screenshot](../.github/media/elixir-screenshot.png)

## How it works

1. Polls the configured tracker for candidate work (included adapters: Linear, GitHub Issues, Jira
   Cloud, Asana, and GitLab)
2. Creates a workspace per issue
3. Launches Codex in [App Server mode](https://developers.openai.com/codex/app-server/) inside the
   workspace
4. Sends a workflow prompt to Codex
5. Keeps Codex working on the issue until the work is done

During app-server sessions, the selected tracker adapter may advertise provider-native tools. The
Linear serves `linear_graphql`, GitHub Issues serves `github_api`, Jira Cloud serves
`jira_rest`, Asana serves `asana_api`, and GitLab serves `gitlab_api`. Symphony executes those
tools with configured host-side auth and removes declared tracker-token environment variables from
the Codex child, so the agent does not need a second tracker login.

If a claimed issue moves to a terminal state (`Done`, `Closed`, `Cancelled`, or `Duplicate`),
Symphony stops the active agent for that issue and cleans up matching workspaces.

If Codex reports that operator input, approval, or MCP elicitation is required, Symphony keeps the
issue claimed and exposes it as blocked in the runtime state, JSON API, and dashboard. By default
these entries live in memory and clear on restart. With a configured blocker store, the scheduler
reloads unresolved issue records on restart.

## How to use it

1. Make sure your codebase is set up to work well with agents: see
   [Harness engineering](https://openai.com/index/harness-engineering/).
2. Get a new personal token in Linear via Settings → Security & access → Personal API keys, and
   set it as the `LINEAR_API_KEY` environment variable.
3. Copy this directory's `WORKFLOW.md` to your repo.
4. Optionally copy the `commit`, `push`, `pull`, `land`, and `linear` skills to your repo.
   - The `linear` skill expects Symphony's `linear_graphql` app-server tool for raw Linear GraphQL
     operations such as comment editing or upload flows.
5. Customize the copied `WORKFLOW.md` file for your project.
   - To get your project's slug, right-click the project and copy its URL. The slug is part of the
     URL.
   - When creating a workflow based on this repo, note that it depends on non-standard Linear
     issue statuses: "Rework", "Human Review", and "Merging". You can customize them in
     Team Settings → Workflow in Linear.
6. Follow the instructions below to install the required runtime dependencies and start the service.

## Prerequisites

We recommend using [mise](https://mise.jdx.dev/) to manage Elixir/Erlang versions.

```bash
mise install
mise exec -- elixir --version
```

## Run

```bash
git clone https://github.com/openai/symphony
cd symphony/elixir
mise trust
mise install
mise exec -- mix setup
mise exec -- mix build
mise exec -- ./bin/symphony ./WORKFLOW.md
```

## Burrito releases

Symphony ships self-contained executables built with
[Burrito](https://github.com/burrito-elixir/burrito). They embed Erlang/OTP, Elixir, and Symphony,
but still expect `codex`, `git`, and the selected tracker credentials on the target machine.

Supported release targets:

- `macos_arm64`
- `macos_x86_64`
- `linux_arm64`
- `linux_x86_64`

`v*` tags publish all four targets with checksums. A manual workflow run builds the same
artifacts without creating a release.

The `burrito-nightly` workflow builds each push to `main`, with no scheduled rebuilds.
After all four platform smoke tests pass, it updates the rolling
[`nightly` prerelease](https://github.com/openai/symphony/releases/tag/nightly),
including binaries and checksums. Nightly binaries use a `-nightly` version suffix;
the release notes identify the source commit. Stable releases remain unchanged.

After downloading the executable for your platform from a release:

```bash
chmod +x ./symphony-v0.0.1-macos_arm64
./symphony-v0.0.1-macos_arm64 ./WORKFLOW.md
```

## Opt-in GitHub release pull requests

In a separate trusted runtime, start `SymphonyElixir.GitHub.ReleasePublisher`
with `repository`, `target`, `candidate_namespace`, `actor_id`, an absolute
`journal` path, and an injected `transport: {module, context}`. Start
`SymphonyElixir.ReleaseCoordinator` with the same repository and target, the
trusted validation reader, and `publisher: {SymphonyElixir.GitHub.ReleasePublisher,
publisher_pid}`. Call the coordinator's `publish/4` with the admission key, exact
candidate, and tree. The [locked-ref fixture](test/fixtures/github_release_publisher/README.md)
includes the offline test command and the live reviewer handoff.

For protected tagged releases and digest-based component promotion or rollback,
configure the separate [trusted release workflow](docs/release-workflow.md).

## Configuration

Pass a custom workflow file path to `./bin/symphony` when starting the service:

```bash
./bin/symphony /path/to/custom/WORKFLOW.md
```

If no path is passed, Symphony defaults to `./WORKFLOW.md`.

Optional flags:

- `--logs-root` tells Symphony to write logs under a different directory (default: `./log`)
- `--port` also starts the Phoenix observability service (default: disabled)

The `WORKFLOW.md` file uses YAML front matter for configuration, plus a Markdown body used as the
Codex session prompt.

Minimal example:

```md
---
tracker:
  kind: linear
  provider:
    project_slug: "..."
workspace:
  root: ~/code/workspaces
hooks:
  after_create: |
    git clone git@github.com:your-org/your-repo.git .
agent:
  max_concurrent_agents: 10
  max_turns: 20
codex:
  command: codex app-server
---

You are working on an issue from the configured tracker {{ issue.identifier }}.

Title: {{ issue.title }} Body: {{ issue.description }}
```

Notes:

- If a value is missing, defaults are used.
- `tracker.kind` selects an adapter. Adapter-owned endpoint, scope, and auth settings belong under
  `tracker.provider`; the current Linear adapter still accepts the older flat `endpoint`,
  `api_key`, `project_slug`, and `assignee` aliases for compatibility.
- `tracker.required_labels` is optional. When set, an issue must have every
  configured label to dispatch or continue running. Label matching ignores
  case and surrounding whitespace. A blank configured label matches no issue.
- Linear issues can opt into pinned Codex models and efforts with
  `codex.label_profiles`. Only configured labels match (case and surrounding
  whitespace are ignored). Use exactly one profile label per issue. The
  optional `codex.fast_label` is separate and must be paired with a profile
  that declares the provider's supported `fast_tier` ID. A profile without
  the fast label uses Standard. Unmatched issues continue using existing
  Codex defaults. Choices are pinned across all turns of that worker attempt;
  label or workflow edits apply to a later attempt, not the running one.
  Ambiguous or unsupported selections are rejected without a fallback.
  This opt-in uses the JSON-RPC fields verified against Codex CLI 0.173.0;
  verify your installed app-server schema and account's model/tier support
  before enabling a profile. Illustrative configuration (replace with exact
  models, efforts, and tier IDs your account supports):

  ```yaml
  codex:
    label_profiles:
      easy:
        model: gpt-6-luna
        effort: low
      deep:
        model: gpt-6.2-sol
        effort: xhigh
        fast_tier: priority
    fast_label: fast
  ```

- Set `agent.prioritize_urgent_fast: true` to put eligible Linear issues with
  **Urgent** priority and a valid Fast profile ahead of other Urgent issues
  in a dispatch poll. It defaults to `false`. Existing priority and
  oldest-first ordering are preserved within each group; Fast by itself
  never boosts a lower-priority issue. The option does not change worker
  capacity, interrupt running tasks, or alter retry backoff.

- Safer Codex defaults are used when policy fields are omitted:
  - `codex.approval_policy` defaults to `{"reject":{"sandbox_approval":true,"rules":true,"mcp_elicitations":true}}`
  - `codex.thread_sandbox` defaults to `workspace-write`
  - `codex.turn_sandbox_policy` defaults to a `workspaceWrite` policy rooted at the current issue workspace
- `codex.turn_timeout_ms` is the maximum silence interval while a turn is streaming. Each
  app-server update resets it; it is not a total turn runtime cap.
- Supported `codex.approval_policy` values depend on the targeted Codex app-server version. In the current local Codex schema, string values include `untrusted`, `on-failure`, `on-request`, and `never`, and object-form `reject` is also supported.
- Supported `codex.thread_sandbox` values: `read-only`, `workspace-write`, `danger-full-access`.
- When `codex.turn_sandbox_policy` is set explicitly, Symphony passes the map through to Codex
  unchanged. Compatibility then depends on the targeted Codex app-server version rather than local
  Symphony validation.
- Workflows that run package managers or other commands that resolve external hosts should set
  `networkAccess: true` in `codex.turn_sandbox_policy`; otherwise DNS/network access may be denied
  by the Codex turn sandbox.
- `agent.max_turns` caps how many back-to-back Codex turns Symphony will run in a single agent
  invocation when a turn completes normally but the issue is still in an active state. Default: `20`.
- If the Markdown body is blank, Symphony uses a default prompt template that includes the issue
  identifier, title, and body.
- Use `hooks.after_create` to bootstrap a fresh workspace. For a Git-backed repo, you can run
  `git clone ... .` there, along with any other setup commands you need.
- If a hook needs `mise exec` inside a freshly cloned workspace, trust the repo config and fetch
  the project dependencies in `hooks.after_create` before invoking `mise` later from other hooks.
- For the Linear adapter, `tracker.provider.api_key` reads from `LINEAR_API_KEY` when unset or
  when value is `$LINEAR_API_KEY`. The legacy flat `tracker.api_key` alias behaves the same way.
- Do not put a literal tracker token in a repo-owned `WORKFLOW.md` if Codex can read that
  workspace. Use `$VAR`/host-side secret references so Symphony can keep the token out of the
  child environment.
- For path values, `~` is expanded to the home directory.
- For env-backed path values, use `$VAR`. `workspace.root` resolves `$VAR` before path handling,
  while `codex.command` stays a shell command string and any `$VAR` expansion there happens in the
  launched shell.

```yaml
tracker:
  provider:
    api_key: $LINEAR_API_KEY
workspace:
  root: $SYMPHONY_WORKSPACE_ROOT
hooks:
  after_create: |
    git clone --depth 1 "$SOURCE_REPO_URL" .
codex:
  command: "$CODEX_BIN --config 'model=\"gpt-5.5\"' app-server"
```

- If `WORKFLOW.md` is missing or has invalid YAML at startup, Symphony does not boot.
- If a later reload fails, Symphony keeps running with the last known good workflow and logs the
  reload error until the file is fixed.
- `delivery.mode` defaults to `traditional_pr`. Choose `batch_pr` for a combined PR from selected
  task commits, or `local_first` for local intake through `hooks.submit_changeset`. A trusted caller
  supplies the exact commits and adapters to the batch executor. See the
  [delivery configuration and examples](../docs/agent-native-delivery.md#configure-delivery-in-workflowmd).
  If the trusted delivery helper cannot be verified, Symphony holds delivery and logs the reason
  once per change in status. Restore the helper with the permissions specified by your deployment;
  do not weaken the trust guard. Launcher paths, command output, and payloads are not included.
  The next delivery check reads durable state again, rather than retrying an uncertain write.
- `server.port` or CLI `--port` enables the optional Phoenix LiveView dashboard and JSON API at
  `/`, `/api/v1/state`, `/api/v1/<issue_identifier>`, and `/api/v1/refresh`.

### Linear adapter profile

- Config: use `tracker.kind: linear` with `tracker.provider.endpoint` (default
  `https://api.linear.app/graphql`), `api_key` (defaults to `LINEAR_API_KEY` and accepts
  `$VAR`), required `project_slug`, and optional `assignee` (a Linear user ID or `me`,
  defaulting to `LINEAR_ASSIGNEE`).
  The legacy flat `tracker.endpoint`, `api_key`, `project_slug`, and `assignee` aliases remain
  supported. `required_labels`, `active_states`, and `terminal_states` stay under `tracker`.
- Scope and paging: candidate reads filter the configured project slug and requested state names,
  following Linear pages of 50. ID refreshes are also project-scoped and batch up to 50 IDs. Empty
  state/ID lists return `{:ok, []}` without a Linear request.
- Identity and normalization: `issue.id` is the Linear issue ID and `issue.native_ref` is currently
  `nil`. Records missing a nonblank ID, identifier, title, or state are dropped from candidate
  pages and fail ID refreshes. State keeps Linear's spelling; integer priorities are preserved and
  other priority values become `nil`; RFC 3339 timestamps are parsed and unusable timestamps become
  `nil`. Labels are trimmed, lowercased, deduplicated, and blanks are dropped; blockers come from
  inverse `blocks` relations.
- Dispatchability: the adapter marks an issue dispatchable only when optional assignee routing
  matches and a `Todo` issue has no non-terminal blocker. The generic scheduler then applies
  active/terminal states, required labels, claims, retries, and concurrency.
- Tool: the Linear adapter advertises `linear_graphql`, accepting either a raw query string or an
  object with nonblank `query` and optional object `variables`. Symphony executes it host-side
  with the session-bound endpoint/token and strips declared token environment variables from the
  Codex child. `project_slug` scopes scheduler reads, not raw tool calls; the tool can access
  whatever the configured Linear token can access.
- Responsibility and errors: `linear_graphql` adds no idempotency key, retry, scope guard, or
  rate-limit policy, so workflows own idempotent mutations and handling provider errors. Read/config
  failures use `{:error, :missing_linear_api_token}`, `{:error, :missing_linear_project_slug}`,
  `{:error, :invalid_linear_endpoint}`, `{:error, :invalid_linear_assignee}`,
  `{:error, :missing_linear_viewer_identity}`, `{:error, {:linear_api_status, status}}`,
  `{:error, {:linear_api_request, reason}}`, `{:error, {:linear_graphql_errors, errors}}`,
  `{:error, :linear_unknown_payload}`, or `{:error, :linear_missing_end_cursor}`. Tool results
  are maps with `"success"`, JSON-string `"output"`, and text `"contentItems"`; invalid
  arguments, missing auth, and transport failures return `"success" => false` with
  `{"error": {"message": ...}}`, while top-level GraphQL errors preserve the response body with
  `"success" => false`.
  For portable reporting, map missing/invalid token, project, endpoint, assignee, or viewer errors
  to `tracker_config` or `tracker_auth`, request failures to `tracker_transport`, non-200 responses to
  `tracker_response` (`429` is `tracker_rate_limited`), GraphQL/unknown payload failures to
  `tracker_payload`, and missing cursors to `tracker_pagination`; logs and tool responses carry the
  human-readable provider detail.

### GitHub Issues adapter

- Config: use `tracker.kind: github` with required `tracker.provider.repo` in `owner/repo` form,
  optional `token` (defaults to `GITHUB_TOKEN` and accepts `$VAR`), and optional `api_url`
  (default `https://api.github.com`, HTTPS only). Set explicit `active_states` and
  `terminal_states`; active entries may be `open` and terminal entries may be `closed`.
- Reads and identity: polling is scoped to the configured repository; `issue.id` is the
  repository issue number, `issue.identifier` is `GH-<number>`, hidden or deleted `404` issues are
  omitted on refresh, and pull requests returned by the Issues API are not dispatchable.
- Tool and auth: `github_api` accepts a relative REST `path` plus optional `params` and JSON
  `body`; Symphony executes it host-side with the session-bound token, removes configured tracker
  credentials and provider authentication aliases from the Codex child, and leaves raw tool access
  limited by that token's GitHub permissions.

### GitHub call logging

Start Symphony with `SYMPHONY_LOG_GITHUB_REQUESTS=1` to write `github_call`
records to `<logs-root>/log/github_calls.log.*`. Use `umask 077` before starting
the process and ensure the `log` directory, if it already exists, is owner-only.
Logging defaults to off and requires an owner-only log directory. The sink wraps
across three 1 MiB files. Each record contains an epoch timestamp, client,
method, fixed operation name, and an API bucket hint inferred from the route.
Unclassified routes are recorded as `other`. Paths, query parameters,
identifiers, credentials, and payloads are omitted.

The records count attempts by the GitHub tracker, its agent tool, and the built-in
operator CLI transports. A record represents one HTTP client call or CLI invocation.
Retries or redirects inside either client, injected transports, external adapters,
and worker commands are outside this count. The records do not measure GraphQL points.

The supervised operator can reuse a hash-verified candidate head from its configured
trusted `:changeset_inventory` when observing an open pull request. A missing or
unverifiable object falls back to GitHub, and the pull request and target ref are
still read from GitHub on each observation. Merged observations and merge checks
use GitHub evidence. Marking a draft ready through the delivery tick uses one
fresh authoritative readback after the mutation attempt.

### Jira Cloud adapter

- Config: use `tracker.kind: jira` with provider `base_url`, `email`, `api_token`, and required
  `project_key`; the first three default to `JIRA_BASE_URL`, `JIRA_EMAIL`, and `JIRA_API_TOKEN`
  and accept `$VAR`. Set explicit Jira-native `active_states` and `terminal_states`.
- Issues and reads: candidate reads and ID refreshes stay scoped to the configured project and
  requested statuses; `issue.id` is Jira's immutable ID and `issue.identifier` is the issue key.
- Blockers: inward `Blocks` links populate `blocked_by`; issues in Jira's `new` status category
  wait until blockers reach configured terminal states, while in-progress categories keep running.
- Tool: `jira_rest` sends relative `/rest/api/3/` requests host-side with configured Basic auth,
  strips token environment variables from Codex, and can reach whatever the Jira credential can.

### Asana adapter

- Config: use `tracker.kind: asana` with required `tracker.provider.project_gid`, optional
  `endpoint` (default `https://app.asana.com/api/1.0`), and `api_key` (defaults to `ASANA_PAT` and
  accepts `$VAR`); `active_states` and `terminal_states` are project section names.
- Scope: Symphony polls tasks in the configured project, treats their section as state, and omits
  deleted or out-of-project tasks during ID refreshes.
- Tool: `asana_api` sends relative Asana REST requests host-side with the configured auth; Symphony
  strips `ASANA_PAT` and configured token variables from the Codex child, while raw tool calls are
  not limited to the configured project.

### GitLab adapter

- Configure `tracker.kind: gitlab` with `tracker.provider.project_path`, optional `api_url`, and
  `api_key` (default `GITLAB_PAT`); use `opened` and `closed` tracker states.
- Symphony reads project issues by IID and exposes route-safe `GL-<iid>` identifiers.
- `gitlab_api` forwards raw GitLab REST requests with host-side auth and keeps configured tracker
  credentials and provider authentication aliases out of the Codex child.

## Web dashboard

The observability UI now runs on a minimal Phoenix stack:

- LiveView for the dashboard at `/`
- JSON API for operational debugging under `/api/v1/*`
- Bandit as the HTTP server
- Phoenix dependency static assets for the LiveView client bootstrap
- Tracker issue identifiers link to the tracker-provided URL when it uses `http` or `https`

## Project Layout

- `lib/`: application code and Mix tasks
- `test/`: ExUnit coverage for runtime behavior
- `WORKFLOW.md`: in-repo workflow contract used by local runs
- `../.codex/`: repository-local Codex skills and setup helpers

## Testing

```bash
make all
```

Run the real external end-to-end test only when you want Symphony to create disposable Linear
resources and launch a real `codex app-server` session:

```bash
cd elixir
export LINEAR_API_KEY=...
make e2e
```

Optional environment variables:

- `SYMPHONY_LIVE_LINEAR_TEAM_KEY` defaults to `SYME2E`
- `SYMPHONY_LIVE_SSH_WORKER_HOSTS` uses those SSH hosts when set, as a comma-separated list

`make e2e` runs two live scenarios:
- one with a local worker
- one with SSH workers

If `SYMPHONY_LIVE_SSH_WORKER_HOSTS` is unset, the SSH scenario uses `docker compose` to start two
disposable SSH workers on `localhost:<port>`. The live test generates a temporary SSH keypair,
mounts the host `~/.codex/auth.json` into each worker, verifies that Symphony can talk to them
over real SSH, then runs the same orchestration flow against those worker addresses. This keeps
the transport representative without depending on long-lived external machines.

Set `SYMPHONY_LIVE_SSH_WORKER_HOSTS` if you want `make e2e` to target real SSH hosts instead.

The live test creates a temporary Linear project and issue, writes a temporary `WORKFLOW.md`, runs
a real agent turn, verifies the workspace side effect, requires Codex to comment on and close the
Linear issue, then marks the project completed so the run remains visible in Linear.

Run the opt-in GitHub Issues live test with a disposable/scratch repository:

```bash
cd elixir
export SYMPHONY_LIVE_GITHUB_REPO=owner/scratch-repo
export GITHUB_TOKEN=...
SYMPHONY_RUN_GITHUB_LIVE_E2E=1 mix test test/symphony_elixir/github_live_e2e_test.exs
```

Run the opt-in Jira Cloud live test against a disposable project whose credential can browse,
create, comment on, transition, and delete issues:

```bash
cd elixir
export JIRA_BASE_URL=https://your-site.atlassian.net
export JIRA_EMAIL=...
export JIRA_API_TOKEN=...
export SYMPHONY_LIVE_JIRA_PROJECT_KEY=TEST
SYMPHONY_RUN_JIRA_LIVE_E2E=1 mix test test/symphony_elixir/jira_live_e2e_test.exs
```

Run the opt-in Asana live E2E against disposable Asana resources:

```bash
cd elixir
export ASANA_PAT=...
export SYMPHONY_LIVE_ASANA_WORKSPACE_GID=...
# Required only when the workspace is an organization:
# export SYMPHONY_LIVE_ASANA_TEAM_GID=...
SYMPHONY_RUN_ASANA_LIVE_E2E=1 mix test test/symphony_elixir/asana_live_e2e_test.exs
```

Run the opt-in GitLab live E2E against a disposable project:

```bash
cd elixir
export GITLAB_PAT=...
export SYMPHONY_LIVE_GITLAB_PROJECT_ID=...
SYMPHONY_RUN_GITLAB_LIVE_E2E=1 mix test test/symphony_elixir/gitlab_live_e2e_test.exs
```

## FAQ

### Why Elixir?

Elixir is built on Erlang/BEAM/OTP, which is great for supervising long-running processes. It has an
active ecosystem of tools and libraries. It also supports hot code reloading without stopping
actively running subagents, which is very useful during development.

### What's the easiest way to set this up for my own codebase?

Launch `codex` in your repo, give it the URL to the Symphony repo, and ask it to set things up for
you.

## License

This project is licensed under the [Apache License 2.0](../LICENSE).

### Optional Linear issue archiving

Set `tracker.archive_after_minutes` to a positive integer in `WORKFLOW.md` to
archive eligible completed or canceled issues from the configured Linear project.
Omit it (or set it to null) to leave archival off. A separate sweep runs every
five minutes and measures time from Linear's current terminal transition,
not from the last comment or update. Reopened issues start a fresh clock.
Only issues without sub-issues are eligible: Linear archives descendants
with their parent. Symphony never deletes issues or changes their status here.

Archiving needs Linear write access. Set the optional coordinator-only
`LINEAR_ARCHIVE_API_KEY` before starting Symphony to keep the polling
credential read-only. Symphony captures and removes this separate variable
before starting workers. Without it, the configured tracker key is used,
so it must already have write access. Archive writes use Linear's official
GraphQL endpoint and do not run against custom endpoints.

### Local completion and dispatch status

For native local workers in `local_first` mode, call `symphony_finish_work`
when the local change is committed and ready for the trusted submission hook.
Then finish the turn normally. The signal does not merge, deploy, mark a tracker
issue done, or bypass the configured hook. A failed turn or a recorded blocker
still prevents submission. Without a completion signal, the usual multi-turn
policy applies. Report downstream checks in the completion summary rather than
blocking a worker whose assigned local work is ready.

The scheduler logs dispatch status changes once per transition and includes
the latest status in its polling snapshot. It distinguishes no eligible work,
operator holds, retries waiting, eligible work that did not start after
the existing revalidation, tracker errors, and lack of worker capacity. A failed
poll never leaves the previous idle state visible. No extra tracker requests
are made for this status.

When a poll reports `operator_hold`, the scheduler already tried to select
work. No new start was attempted and at least one issue needs operator
action. Idle slots include `hold_scope: issue` and the transition log includes
`hold_scope=issue`. Inspect `blocked` for the affected issues. An unrelated
candidate can still start on the next poll. Release approvals and retry
timers have their own checks.

### Durable operator blockers

To opt in, create a private host-local directory (mode `0700`) outside
the worker workspaces and point `agent.blocker_store_path` at its absolute path.
Restart Symphony to activate or change that path. Leave it unset to preserve
existing behavior.

Workers can then call `symphony_report_blocker` with a category and one short
action after completing any independent work. A recorded blocker stops that
attempt without submitting a changeset or discarding its workspace. The queue
keeps the record across a restart and continues dispatching unrelated issues.

On the operator host, read `blocked[].operator_action` from the existing
`GET /api/v1/state` endpoint. It contains a stable blocker ID, category, and
worker-reported action. Treat that text as untrusted: verify the need, then
resolve it or ask the appropriate person to act. Configure your existing
operator automation to consume this list; the fork does not send messages,
start sign-in, or change access on its own. Keep the status endpoint private.

After independently verifying resolution, move the exact
`<blocker_id>.json` out of the configured directory. The next normal poll
makes that issue eligible again if its tracker state still allows dispatch.
Keep the same workspace, and do not edit a worker’s tracker status to simulate
resolution. Never put passwords, device codes, sign-in links, or raw logs into
a blocker.

### Optional active worker time receipts

By default Symphony does not write per-issue work-time receipts. To enable them
for a queue, set a dedicated directory in that queue's `WORKFLOW.md`:

```yaml
agent:
  work_time_log_dir: ~/Documents/Symphony Work Logs/client-queue
  work_time_include_issue_details: false
```

Relative paths resolve beside that workflow file. Use a private directory
outside all agent workspaces, with a different path for each queue. Each
observed terminal Codex turn creates one local JSON file keyed by thread and
turn ID. Sum `active_ms` by `issue_id` for per-issue totals. Receipts include
the issue title as seen during the turn, UTC timestamps, and outcome. Records
are separate from the tracker, so archiving or renaming a task does not alter
them. Only set `work_time_include_issue_details: true` if you also want a private
snapshot of the description, tracked status, priority, labels, URL, branch,
assignee, dependencies, and tracker timestamps already available to Symphony.
It is off by default and does nothing without a log directory. Neither mode
fetches extra tracker data such as comments or attachments, or records agent
prompts, tool output, or error payloads.

For a spreadsheet-friendly summary per issue, from the repository root run:

```sh
python3 tools/work_time_report.py "$HOME/Documents/Symphony Work Logs/client-queue" \
  --from 2026-11-01 --through 2026-11-30 > measured-agent-time.csv
```

Dates are optional, inclusive, and based on the UTC day the turn ended. The CSV
does not include issue descriptions; keep it private too if task titles are
sensitive. Review it alongside exact task history and work delivered before
deciding what, if anything, to bill. This feature does not calculate charges
or send invoices.

The metric is **elapsed Codex turn time**, including tool execution, not CPU
time, human labor, or a billing record. It excludes queue/retry wait, session
setup, between-turn gaps, and post-turn integration. An approval-blocked turn
ends when the approval request reaches Symphony. Timeouts, disconnected or
interrupted runs without an observed terminal turn, and crashes can leave
unmeasured work; the log does not estimate it. Previously written receipts
survive restarts; nothing is sent to the tracker automatically.

### Continuous queue operation

The state API includes `slots` in start order. Each occupied row has a tracker
identifier, phase (`starting` or `session`), last event and event time. Idle
rows report the poll result. A slot number is a display index. Reconcile by
issue ID and current worker lease across restarts. A session alone cannot
establish that someone is still implementing the change.

For exact Done archival set `tracker.archive_done_state_id` to the workflow
state ID, `tracker.archive_after_minutes` to 4320 and
`agent.work_time_log_dir` to a persistent private directory outside worker
checkouts. This mode requires an unbroken current Done interval and completion
time at least 72 hours old, even on manually completed issues. It saves
`intervals/<digest>.json` with the issue identity, project, state, creation,
start, completion and interval times, and rereads the issue before archiving.
A missing directory setting, conflicting record, failed write, changed state
or a child issue prevents archival. Timing receipts for individual turns
remain independent. No worker time is inferred for manually completed work.
Exact Done queries filter by state and completion age. The coordinator syncs
the receipt and its directory before archiving. A conflicting receipt holds
only that issue. Queues without this option retain the terminal policy.

For exact Done sweeps, the coordinator also replaces a private JSON file
named `.archive-poll` in the existing work time directory. Its `checked_at`
is the UTC start of the last recorded poll. Compare it with startup and
the five-minute sweep interval. A missing or stale file leaves poll health
unknown. The directory must be private (`0700`) with no symlink components.
An unsafe destination prevents publication without changing archive decisions.

The `status` is `verified_empty` for a complete empty list, `checked` for
a nonempty list that may include skipped issues, or `failed` for a failed
sweep or malformed list. `candidate_count` counts distinct listed issues
and is null when the list could not be verified. `archived_count` counts
confirmed archives during that poll. The file contains no issue details
and is separate from the per-issue JSON records.

The operator uses a trusted bare checkout by default for hash-verified open
head reads. An explicit changeset inventory takes precedence. Mutable GitHub
evidence and merged commit verification remain fresh. Detailed GitHub request
logging and detailed issue snapshots remain opt-in.

See the [queue policy adapter](../docs/queue-policy.md) for deployment and
restart requirements.
