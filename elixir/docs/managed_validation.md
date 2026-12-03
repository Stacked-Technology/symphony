# Managed local validation

Enable managed validation only through the private operator runtime settings.
The job builder stages the exact combined Git candidate and supplies the
complete changed paths, including both sides of renames. Declare dependencies
and suites in trusted operator policy. Use `suite: "check"` for one affected
deterministic suite, or `suites: ["build", "check"]` for the complete affected
set. The coordinator runs the set in suite ID order under one lease. The
archive receives each command's evidence and attests one result. Broader
selection or a missing command holds delivery.

## Opt-in build and test caches

- Set `artifact_cache: %{staging_root: path, outputs: ["bundle.tar"]}` in
  managed settings. Put the staging root in a private, operator-provisioned
  directory separate from the checkouts and receipt store. The command plan
  gets a fresh `SYMPHONY_VALIDATION_OUTPUT_DIR` per execution. Write and finish
  testing the listed regular files there before the last check exits. Each
  file is limited to 64 MiB.
- The existing private receipt store holds one immutable blob per SHA-256
  digest. The archive callback receives `input` and the measured
  `artifacts` and must attest the exact key and those artifact digests. Use
  `ValidationReceiptStore.fetch_artifacts/3` to reverify the producer and all
  expected bytes before handing a digest to another trusted operation.
  `ValidationReceiptStore.read_artifact/2` verifies bytes for an already
  authorized digest.
- Set `tool_cache: %{root: path, kind: :ccache}` for a shared compiler
  cache, or use `:go` for a shared Go module cache. Each Go suite receives a
  fresh build cache because Go stores test results there. The shared namespace
  includes the declared immutable input digests, toolchain, environment,
  architecture, policy and isolation. All inputs affecting correctness,
  including resolved dependencies, must be in the job's validation identity.
  The configured tool still runs unless an exact successful artifact
  receipt and its completed ledger entry verify. Final failure-isolation
  validation always executes.
- Keep receipt and archive storage inaccessible from the command sandbox.
  Expose the fresh export directory and the selected tool cache only to
  approved, isolated tooling. Keep shared tool caches within their trust
  domain and use tools that verify their own cache entries. The runtime
  leaves staging data and an outstanding lease for operator reconciliation
  when the outcome is uncertain.

## Failure evidence

To keep diagnostics, configure `launch.capture_log` as an operator callback
that accepts the generated key, exact terminal evidence and bounded output.
Return `:ok` after registering a private diagnostic or a redacted excerpt.
Use the failure isolation evidence callback to supply a trusted key map or
lookup function for routing. Lookups can see records created during probes.
Delivery routes carry the opaque reference. Archive the output only in a
trusted destination with the relevant access controls.

## Dependency groups

The grouped isolation interfaces take a map from selected changeset IDs to
their prerequisites within the same ordered selection. Omit prerequisites
that the planner has already completed. Pass the same map to
`BatchIsolation.run/4` and `BatchFailureRouting.route/4`. Each probe receives
a flat candidate in the original commit order. Grouped results become a flat,
dependency-closed release list after routing, subject to fresh exact validation
by the delivery integration. A `:dependency_group` route defers the named
group and includes the proved combination in `with_changesets`.

## Adaptive delivery and speculative checks

For the built-in supervised operator runtime, use the top-level
`integration_window` and `speculation` options and the guarded launcher
operations in the `OperatorDeliveryRuntime` documentation. It obtains
scheduling evidence after loading eligible changes, and durably claims each
speculative check. The adapter contract below is for a trusted caller that
owns its own progression loop; the adapter does not trigger projection on
its own. Choose one scheduling contract rather than configuring both.

Set `config.settings.integration_window` in private operator settings with
`max_wait_ms`, `budget`, `default_cost`, and `component_costs`. The trusted
`delivery_load` request carries `scope`, `limit`, and the coordinator's
monotonic `now_ms` when the window is configured. A ready reply adds
`available_slots` and supplies `queued_at_ms`, `urgent`, and `components`
for every eligible row, or every admitted row when using the ChangesetStore.
Use the request's `now_ms` minus the trusted queue age in milliseconds.
Legacy loading uses the existing request and ready reply.

To enable speculative checks, set `config.settings.speculative_validation`
to `true`, configure managed validation, and register the read-only
`delivery_load_speculative` launcher operation. When the progress owner has
independently verified that its predecessor is still pending, call
`load_speculative.(scope, limit, pending)` with the pending
`repository`, `target`, `base`, `head`, and `tree`. The launcher receives
`scope`, `limit`, the pending `predecessor` as `{base, head, tree}`, and
`now_ms` when a window is configured.

The reply has exactly the scoped envelope below. The launcher independently
observes the actual target. The adapter checks its tree against the pending
base commit in the trusted local checkout. The projected commits must descend from
`base` and omit predecessor work. Include completed prerequisites needed for
the projected selection. With a window, use the same scheduling fields as
for a ready reply.

```text
scope, status = "speculative", actual_base = {head, tree},
predecessor = {base: {head, tree}, candidate: {head, tree}},
base, base_tree, eligible, completed, available_slots
```

The adapter returns `{:speculative, summary}` only on this callback. Its
separate validator runs the managed checks under the speculative purpose,
archives `purpose: :speculative` and `release_evidence: false`, and uses a
speculative key namespace for both the durable receipt and the advisory
result. Publication requires a dedicated normal validation result and
fresh admission after the predecessor lands. Keep normal progress and
reconciliation active while the speculative result is available.

Artifact and tool cache settings apply to managed validation because approved
commands run through the local validation worker. The guarded JSON launcher
has its own minimal environment. An external `delivery_validate` launcher
owns the cache policy for any build it launches.
