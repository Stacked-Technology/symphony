defmodule SymphonyElixir.DeliveryCycle do
  @moduledoc """
  One bounded, opt-in tick for a trusted delivery owner. DeliveryLoop
  schedules it and supplies admission for speculative work.

  The owner must serialize calls per configured repository/target. Each
  adapter must bound its I/O. The durable store owns candidate retention and
  an atomic, single outstanding intent per scope across restarts. A newly
  acquired claim permits one publication request; an outstanding claim is
  only read back on later ticks. A missing remote PR after an ambiguous
  attempt is not proof that the write can be retried.

  Only the validation adapter can execute checks and attest that it validated
  the exact detached checkout of the supplied head and tree at its base.
  The publisher must enforce fresh target/head protection and required
  policy at acceptance, not just trust this module's earlier snapshot.
  A published PR is not a merge, task completion, or deployment.

  Set the trusted adapters' optional `:integration_window` map to
  `max_wait_ms`, `budget`, `default_cost`, and `component_costs` from
  IntegrationWindow policy. The existing `batch_size` caps the window.
  A ready summary then includes `available_slots` and each eligible row
  includes `queued_at_ms` (in the VM's monotonic clock), `urgent`, and
  `components`. Supply these from trusted admission and capacity policy.

  With a separate `:validate_speculative` callback, a loader may return
  `{:speculative, summary}` while progressing a verified pending predecessor.
  This summary has an independently observed `actual_base` snapshot and
  an exact `predecessor` with `base` and `candidate` snapshots (head and tree).
  Its `base` and `base_tree` name the projected inventory's base, which
  must equal the predecessor candidate. The projected `eligible` commits
  must be preparable on that base and exclude predecessor work. The same
  capacity and window rules apply. The loader must continue normal progress
  and provide a freshly admitted `:ready` summary before publication can
  resume. For each continuously pending predecessor the loop admits one
  speculative attempt, including preparation. The validator checks in a
  separate evidence domain. To deduplicate dispatch across owner restarts,
  bind it durably to the speculative purpose, exact candidate and validation
  inputs. The loop checks and discards returned speculative receipts.
  """

  alias SymphonyElixir.{BatchFailureRouting, BatchIsolation, IntegrationPlanner, IntegrationWindow}

  @type scope :: %{repository: String.t(), target: String.t()}
  @type settings :: %{mode: :traditional_pr | :batch_pr | :local_first, scope: scope(), batch_size: 1..32}
  @type candidate :: %{
          base: String.t(),
          head: String.t(),
          tree: String.t(),
          changesets: [String.t()]
        }
  @type intent :: %{id: String.t(), candidate: candidate(), validation_key: String.t()}
  @type verdict :: {:accepted, String.t()} | :stale | :rejected | :unknown
  @type speculative_verdict :: {:ok, map()} | {:wait, :already_claimed} | {:error, term()}
  @type predecessor_identity :: %{base: String.t(), head: String.t(), tree: String.t()}
  @type projection :: {:speculative, predecessor_identity(), (-> {:ok, map()} | {:error, term()})}
  @type speculation_request :: IntegrationWindow.speculation() | {:skip_projection, predecessor_identity()}
  @type isolation :: %{
          max_validations: 3..64,
          evidence: (scope(), candidate() ->
                       {:ok, [BatchFailureRouting.submission()], map() | (String.t() -> String.t() | nil)}
                       | {:error, term()}),
          validate: (scope(), candidate(), :probe | :final -> {:ok, map()} | {:failed, map()} | {:error, term()}),
          record: (scope(), candidate(), [map()] -> :ok | {:error, term()})
        }
  @type adapters :: %{
          optional(:failure_isolation) => isolation(),
          optional(:integration_window) => map(),
          optional(:validate_speculative) => (scope(), candidate() -> speculative_verdict()),
          load: (scope(), pos_integer() ->
                   {:ready, map()} | {:pending, intent()} | {:speculative, map()} | projection() | {:error, term()}),
          prepare: (scope(), String.t(), [String.t()] -> {:ok, candidate()} | {:error, term()}),
          validate: (scope(), candidate() -> {:ok, map()} | {:failed, [map()]} | {:isolate, map()} | {:error, term()}),
          record_failures: (scope(), candidate(), [map()] -> :ok | {:error, term()}),
          claim: (scope(), intent() -> :claimed | {:existing, intent()} | {:error, term()}),
          publish: (scope(), intent() -> verdict()),
          reconcile: (scope(), intent() -> verdict()),
          finish: (scope(), intent(), verdict() -> :ok | {:error, term()})
        }
  @type result ::
          :disabled
          | :idle
          | :failures_recorded
          | :speculative_validation_passed
          | :stale
          | :rejected
          | {:published, String.t()}
          | {:waiting, :no_slots | :predecessor | {:until_ms, integer()}}
          | {:held, atom() | {:launcher_unverified, SymphonyElixir.TrustedAdapterCommand.refusal()}}

  import SymphonyElixir.TrustedAdapterCommand, only: [is_launcher_refusal: 1]

  @recovery_holds [
    :batch_recovery_recorded,
    :batch_recovery_waiting,
    :batch_recovery_handed_off,
    :batch_recovery_exhausted,
    :recovery_unverified
  ]

  @max_inventory 128
  @max_reference_bytes 512

  @doc """
  Advance at most one batch. The store's `record_failures` adapter must record
  routes against the exact candidate and leave unimplicated work queued.
  It can use a durable outbox to notify the affected workers independently.
  `finish` may clear a claim only after a definitive scoped outcome.

  Opt-in `:failure_isolation` accepts ordered submitter metadata and an opaque
  trusted-log registry. Its validator must attest exact snapshots, distinguish
  conclusive test failures from infrastructure errors, and treat the explicit
  `:final` call as an independent fresh run, never as a probe cache hit. The normal validator explicitly
  requests isolation with `{:isolate, failed_snapshot}`. Its authenticated
  failure snapshot counts toward the cap, and the last slot is reserved for
  a fresh receipt on the exact passing combination. The isolation `record`
  adapter must durably record exact routes before publication and leave the
  passing work queued if claiming or publishing fails. Selected prerequisites
  run in the same isolation group. Defer a failing group together using the
  routing adapter's shared evidence.
  """
  @spec tick(settings(), adapters()) :: result()
  def tick(settings, adapters), do: tick(settings, adapters, &match?({:skip_projection, _}, &1))

  @doc false
  @spec tick(settings(), adapters(), (speculation_request() -> boolean())) :: result()
  def tick(%{mode: :traditional_pr}, _adapters, _admit_speculation), do: :disabled

  def tick(%{mode: mode, scope: %{repository: repo, target: target} = scope, batch_size: limit}, adapters, admit_speculation)
      when mode in [:batch_pr, :local_first] and limit in 1..32 and is_map(adapters) do
    if reference?(repo) and reference?(target) and valid_adapters?(adapters) and is_function(admit_speculation, 1) do
      load(Map.take(scope, [:repository, :target]), limit, adapters, admit_speculation)
    else
      {:held, :invalid_settings}
    end
  end

  def tick(_, _, _), do: {:held, :invalid_settings}

  defp load(scope, limit, adapters, admit_speculation) do
    case adapters.load.(scope, @max_inventory) do
      {:pending, intent} ->
        reconcile(scope, intent, adapters)

      {:ready, summary} ->
        advance(scope, summary, limit, adapters)

      {:speculative, summary} ->
        speculate(scope, summary, limit, adapters, admit_speculation)

      {:speculative, predecessor, project} when is_function(project, 0) ->
        load_projection(scope, predecessor, project, limit, adapters, admit_speculation)

      {:error, reason} when reason in @recovery_holds ->
        {:held, reason}

      {:error, {:launcher_unverified, reason}}
      when is_launcher_refusal(reason) ->
        {:held, {:launcher_unverified, reason}}

      _ ->
        {:held, :state_unavailable}
    end
  end

  defp advance(scope, %{base: base} = summary, limit, adapters) do
    with true <- oid?(base),
         {:ok, selected} <- select(summary, limit, Map.get(adapters, :integration_window)) do
      prepare(scope, base, selected, adapters)
    else
      false -> {:held, :invalid_inventory}
      result -> result
    end
  end

  defp advance(_, _, _, _), do: {:held, :invalid_inventory}

  defp select(%{eligible: eligible, completed: %MapSet{} = complete} = summary, limit, policy)
       when is_integer(length(eligible)) and length(eligible) <= @max_inventory do
    plan_limit = if is_nil(policy), do: limit, else: @max_inventory

    case IntegrationPlanner.plan(eligible, complete, plan_limit) do
      {:ok, %{selected: []}} -> :idle
      {:ok, %{selected: ordered}} -> select_window(ordered, summary, limit, policy)
      _ -> {:held, :invalid_inventory}
    end
  end

  defp select(_, _, _), do: {:held, :invalid_inventory}

  defp select_window(ordered, _summary, _limit, nil), do: {:ok, ordered}

  defp select_window(ordered, summary, limit, policy) when is_map(policy) do
    availability = %{now_ms: System.monotonic_time(:millisecond), available_slots: Map.get(summary, :available_slots)}

    case IntegrationWindow.decide(ordered, Map.put(policy, :max_batch, limit), availability) do
      {:start, %{selected: ids}} -> {:ok, Enum.take(ordered, length(ids))}
      {:wait, reason} -> {:waiting, reason}
      {:error, :invalid_window} -> {:held, :invalid_integration_window}
    end
  end

  defp select_window(_, _, _, _), do: {:held, :invalid_integration_window}

  defp load_projection(scope, %{base: base, head: head, tree: tree} = predecessor, project, limit, adapters, admit)
       when is_function(:erlang.map_get(:validate_speculative, adapters), 2) do
    if admit.({:skip_projection, predecessor}) do
      {:waiting, :predecessor}
    else
      case project.() do
        {:ok, %{base: ^head, base_tree: ^tree, actual_base: %{head: ^base}} = summary} ->
          speculate(scope, summary, limit, adapters, admit)

        _ ->
          {:held, :speculation_unverified}
      end
    end
  end

  defp load_projection(_, _, _, _, _, _), do: {:held, :speculation_unverified}

  defp speculate(scope, summary, limit, %{validate_speculative: validate} = adapters, admit)
       when is_function(validate, 2) do
    policy = Map.get(adapters, :integration_window)

    with %{base: base, base_tree: tree, actual_base: actual, predecessor: predecessor, available_slots: slots}
         when is_integer(slots) and slots >= 0 <- summary,
         {:ok, proof} <- IntegrationWindow.speculate(true, actual, predecessor, %{head: base, tree: tree}),
         {:ok, selected} <- speculative_selection(summary, limit, policy, slots) do
      if admit.(proof),
        do: validate_speculation(scope, base, selected, adapters, validate),
        else: {:waiting, :predecessor}
    else
      {:waiting, _} = waiting -> waiting
      {:held, _} = held -> held
      :idle -> :idle
      _ -> {:held, :speculation_unverified}
    end
  end

  defp speculate(_, _, _, _, _), do: {:held, :speculation_unverified}

  defp speculative_selection(_summary, _limit, nil, 0), do: {:waiting, :no_slots}
  defp speculative_selection(summary, limit, policy, _slots), do: select(summary, limit, policy)

  defp validate_speculation(scope, base, selected, adapters, validate) do
    commits = Enum.map(selected, & &1.commit)

    with {:ok, candidate} <- exact_candidate(scope, base, commits, adapters),
         {:ok, receipt} <- validate.(scope, candidate),
         {:ok, _} <- receipt_key(receipt, scope, candidate) do
      :speculative_validation_passed
    else
      {:wait, :already_claimed} -> {:waiting, :predecessor}
      _ -> {:held, :speculative_validation_unconfirmed}
    end
  end

  defp prepare(scope, base, selected, adapters) do
    commits = Enum.map(selected, & &1.commit)

    case exact_candidate(scope, base, commits, adapters) do
      {:ok, candidate} ->
        handle_validation(adapters.validate.(scope, candidate), scope, candidate, selected, adapters)

      :error ->
        {:held, :candidate_unverified}
    end
  end

  defp exact_candidate(scope, base, commits, adapters) do
    with {:ok, %{base: ^base, changesets: ^commits} = candidate} <- adapters.prepare.(scope, base, commits),
         true <- valid_candidate?(candidate) do
      {:ok, Map.take(candidate, [:base, :head, :tree, :changesets])}
    else
      _ -> :error
    end
  end

  defp handle_validation({:ok, receipt}, scope, candidate, _selected, adapters) do
    case receipt_key(receipt, scope, candidate) do
      {:ok, key} -> claim(scope, to_intent(scope, candidate, key), adapters)
      :error -> {:held, :validation_unconfirmed}
    end
  end

  defp handle_validation({:isolate, failure}, scope, candidate, selected, adapters) do
    with %{failure_isolation: isolation} <- adapters,
         {:error, reason} <- attempt_verdict({:failed, failure}, scope, candidate),
         {:ok, dependency_arg} <- isolation_dependencies(selected),
         {:ok, submissions, logs} <- isolation.evidence.(scope, candidate),
         true <- exact_submissions?(submissions, selected) and supported_logs?(logs) do
      isolate(scope, candidate, selected, {submissions, logs, dependency_arg}, reason, adapters)
    else
      _ -> {:held, :isolation_unverified}
    end
  end

  defp handle_validation({:failed, [_ | _] = routes}, scope, candidate, selected, adapters)
       when is_integer(length(routes)) do
    identities = Map.new(selected, &{&1.id, &1.commit})

    if length(routes) <= length(selected) and Enum.all?(routes, &matched_route?(&1, identities)) and
         Enum.uniq_by(routes, & &1.id) == routes and adapters.record_failures.(scope, candidate, routes) == :ok do
      :failures_recorded
    else
      {:held, :failure_routing_unconfirmed}
    end
  end

  defp handle_validation(_, _, _, _, _), do: {:held, :validation_unconfirmed}

  defp isolate(scope, candidate, selected, {submissions, logs, dependency_arg}, reason, adapters) do
    isolation = adapters.failure_isolation
    ordered = Enum.map(selected, & &1.id)
    commits = Map.new(selected, &{&1.id, &1.commit})

    probes = :ets.new(:isolation_probes, [:private])

    validator = fn
      ^ordered ->
        {:error, reason}

      ids ->
        attempt(scope, candidate.base, Enum.map(ids, &Map.fetch!(commits, &1)), adapters, probes)
    end

    result =
      try do
        apply(BatchIsolation, :run, [ordered, validator, isolation.max_validations - 1 | dependency_arg])
      after
        :ets.delete(probes)
      end

    case apply(BatchFailureRouting, :route, [submissions, result, logs | dependency_arg]) do
      {:ok, %{release: [_ | _] = ids, routes: [_ | _] = routes}} ->
        retained = Enum.map(ids, &Map.fetch!(commits, &1))
        finish_isolation(scope, candidate, retained, routes, adapters)

      {:ok, %{hold: %{kind: :no_passing_changesets}, routes: [_ | _] = routes}} ->
        case isolation.record.(scope, candidate, routes) do
          :ok -> :failures_recorded
          _ -> {:held, :failure_routing_unconfirmed}
        end

      _ ->
        {:held, :isolation_unverified}
    end
  end

  defp attempt(scope, base, commits, adapters, probes) do
    case exact_candidate(scope, base, commits, adapters) do
      {:ok, candidate} -> probe(scope, candidate, adapters.failure_isolation.validate, probes)
      :error -> {:unavailable, :candidate_unverified}
    end
  end

  defp probe(scope, candidate, validate, probes) do
    case :ets.lookup(probes, candidate) do
      [{^candidate, verdict}] ->
        verdict

      [] ->
        verdict = attempt_verdict(validate.(scope, candidate, :probe), scope, candidate)
        :ets.insert(probes, {candidate, verdict})
        verdict
    end
  end

  defp finish_isolation(scope, original, retained, routes, adapters) do
    isolation = adapters.failure_isolation

    with {:ok, candidate} <- exact_candidate(scope, original.base, retained, adapters),
         {:ok, receipt} <- isolation.validate.(scope, candidate, :final),
         {:ok, key} <- receipt_key(receipt, scope, candidate),
         :ok <- isolation.record.(scope, original, routes) do
      claim(scope, to_intent(scope, candidate, key), adapters)
    else
      _ -> {:held, :isolated_publication_unverified}
    end
  end

  defp attempt_verdict({:ok, receipt}, scope, candidate) do
    case receipt_key(receipt, scope, candidate) do
      {:ok, _} -> :ok
      :error -> {:unavailable, :validation_unconfirmed}
    end
  end

  defp attempt_verdict({:failed, %{snapshot: snapshot, outcome: :failed, log_ref: log_ref}}, scope, candidate) do
    if snapshot == snapshot(scope, candidate) and (is_nil(log_ref) or reference?(log_ref)) do
      {:error, {:log_ref, log_ref}}
    else
      {:unavailable, :validation_unconfirmed}
    end
  end

  defp attempt_verdict(_, _, _), do: {:unavailable, :validation_unconfirmed}

  defp receipt_key(%{snapshot: observed, outcome: :passed, key: key}, scope, candidate) do
    if observed == snapshot(scope, candidate) and reference?(key), do: {:ok, key}, else: :error
  end

  defp receipt_key(_, _, _), do: :error

  defp snapshot(scope, candidate), do: Map.merge(scope, Map.take(candidate, [:base, :head, :tree]))

  defp isolation_dependencies(selected) do
    ids = MapSet.new(selected, & &1.id)

    dependencies =
      for change <- selected,
          prerequisites = Enum.filter(change.dependencies, &MapSet.member?(ids, &1)),
          prerequisites != [],
          into: %{},
          do: {change.id, prerequisites}

    cond do
      map_size(dependencies) == 0 -> {:ok, []}
      grouped_isolation?() -> {:ok, [dependencies]}
      true -> :error
    end
  end

  defp grouped_isolation? do
    # Both grouped APIs must be deployed together to preserve matching route evidence.
    Code.ensure_loaded?(BatchIsolation) and function_exported?(BatchIsolation, :run, 4) and
      Code.ensure_loaded?(BatchFailureRouting) and function_exported?(BatchFailureRouting, :route, 4)
  end

  defp supported_logs?(logs), do: is_map(logs) or (is_function(logs, 1) and grouped_isolation?())

  defp exact_submissions?(submissions, selected) when is_list(submissions) do
    Enum.map(selected, & &1.id) == for(%{changeset: id} <- submissions, do: id) and
      length(submissions) == length(selected)
  end

  defp exact_submissions?(_, _), do: false

  defp matched_route?(%{id: id, commit: commit, kind: kind}, selected) when kind in [:fails_alone, :interaction],
    do: Map.fetch(selected, id) == {:ok, commit}

  defp matched_route?(_, _), do: false

  defp claim(scope, intent, adapters) do
    case adapters.claim.(scope, intent) do
      :claimed -> complete(scope, intent, adapters.publish.(scope, intent), adapters)
      {:existing, %{id: id} = existing} when id == intent.id -> reconcile(scope, existing, adapters)
      _ -> {:held, :claim_unconfirmed}
    end
  end

  defp reconcile(scope, %{id: id, candidate: candidate, validation_key: key} = intent, adapters) do
    if valid_candidate?(candidate) and reference?(key) and to_intent(scope, candidate, key) == intent and oid?(id) do
      complete(scope, intent, adapters.reconcile.(scope, intent), adapters)
    else
      {:held, :pending_intent_unverified}
    end
  end

  defp reconcile(_, _, _), do: {:held, :pending_intent_unverified}

  defp complete(scope, intent, {:accepted, reference} = verdict, adapters) do
    if reference?(reference) and adapters.finish.(scope, intent, verdict) == :ok do
      {:published, reference}
    else
      {:held, :publication_unconfirmed}
    end
  end

  defp complete(scope, intent, verdict, adapters) when verdict in [:stale, :rejected] do
    if adapters.finish.(scope, intent, verdict) == :ok, do: verdict, else: {:held, :publication_unconfirmed}
  end

  defp complete(_, _, _, _), do: {:held, :publication_unconfirmed}

  defp to_intent(scope, %{base: base, head: head, tree: tree, changesets: changesets} = candidate, key) do
    identity = {:delivery_cycle_v1, scope.repository, scope.target, base, head, tree, changesets}
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic]))
    %{id: Base.encode16(hash, case: :lower), candidate: candidate, validation_key: key}
  end

  defp valid_candidate?(%{base: base, head: head, tree: tree, changesets: [_ | _] = changesets})
       when is_integer(length(changesets)) and length(changesets) <= 32 do
    base != head and Enum.all?([base, head, tree | changesets], &oid?/1) and Enum.uniq(changesets) == changesets
  end

  defp valid_candidate?(_), do: false

  defp valid_adapters?(adapters) do
    [load: 2, prepare: 3, validate: 2, record_failures: 3, claim: 2, publish: 2, reconcile: 2, finish: 3]
    |> Enum.all?(fn {key, arity} -> is_function(Map.get(adapters, key), arity) end) and
      valid_isolation?(Map.get(adapters, :failure_isolation, :disabled))
  end

  defp valid_isolation?(:disabled), do: true

  defp valid_isolation?(%{max_validations: budget, evidence: evidence, validate: validate, record: record}),
    do: budget in 3..64 and is_function(evidence, 2) and is_function(validate, 3) and is_function(record, 3)

  defp valid_isolation?(_), do: false

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, value)

  defp reference?(value) do
    is_binary(value) and byte_size(value) in 1..@max_reference_bytes and String.valid?(value) and
      not Regex.match?(~r/[\x00-\x1f\x7f]/u, value)
  end
end
