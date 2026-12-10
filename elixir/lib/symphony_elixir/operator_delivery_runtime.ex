defmodule SymphonyElixir.OperatorDeliveryRuntime do
  @moduledoc """
  Opt-in supervised owner of one configured delivery scope.

  Trusted application env `:operator_delivery` configures the journals,
  immutable candidate-ref adapters, and guarded local launcher. The
  publisher and merge journal start before the existing DeliveryLoop and
  restart it if lost. The same serialized loop advances a pending published
  draft before asking for new eligible changesets. The launcher's
  `progress_next` must return idle only when no published candidate still
  needs progression; `progress_finish` marks completion only after checked
  merge evidence. With both `progress_rebase_plan` and `progress_requeue`
  registered, a proved unmerged stale batch is rebuilt in the trusted local
  checkout before an exact idempotent requeue CAS. No workspace or workflow configuration can enable this.

  For a source installation, put `import Config` and
  `config :symphony_elixir, :operator_delivery, operator_settings` in an
  absolute, private operator-owned Config file outside the repository and
  all worker write roots. Define `operator_settings` in that file using the
  trusted functions and fixed paths this module accepts. Load it before
  starting Symphony, from the Elixir project directory:

      MIX_ENV=prod mix do loadconfig /absolute/operator/private.exs + run --no-start \
        -e 'SymphonyElixir.CLI.main(System.argv())' -- \
        --i-understand-that-this-will-be-running-without-the-usual-guardrails \
        /absolute/operator/WORKFLOW.md

  An operator-owned OTP release can instead use its build-time private
  `config/runtime.exs`, which is evaluated before the application starts.
  Do not commit machine configuration or put launcher code, credential
  material or writable journal paths into the worker workflow. Launch
  from the trusted operator account; neither startup form loads a private
  config selected by a worker, and ordinary startup stays disabled unless
  explicitly configured.

  To opt into failure isolation, configure managed validation in `:settings`
  and a private `:failure_isolation` map: a bounded `:max_validations`, an
  `:evidence` callback for trusted ordered submissions/logs, and a `:record`
  callback that atomically records exact routes and leaves unimplicated work
  queued. The runtime binds the same managed validator to exact subset
  candidates; callbacks must not publish, assign credentials to workers, or
  represent an unavailable validation as a failed test. Without these
  settings the normal external launcher behavior is unchanged. The record
  callback accepts shared `:dependency_group` deferrals with their exact
  members and interaction context. Defer the group without individual blame.

  The existing `progress_admission` observer may report an exact admitted
  terminal run that could not be attributed safely: echo the complete
  candidate with status `failed`, kind `unattributed`, numeric `run_id`
  and `attempt`. Only report this after verifying the current attempt and
  its failure against the durable admission and complete scoped jobs; do not
  report pending runs, cancellations, unavailable evidence or attributed failures
  already handled by the operator. The scheduled loop records one recovery
  request per exact candidate and attempt in the existing private journal and
  does not retire the active intent, merge, start CI or speculate on it.

  Optional `progress_recovery` receives the exact candidate, numeric run and
  attempt and a stable `request_id`, with kind `unattributed`. It may place
  a diagnosis request in an existing worker queue, without credentials,
  release capabilities, logs or automatic attribution. Deduplicate durably
  by request ID before acknowledging with the identical payload plus status
  `accepted`. The runtime can safely resume an unacknowledged handoff after a
  timeout or restart, and does not replay an acknowledged request. At most
  three handoff attempts are reserved durably, with 15-second and 60-second
  cooldowns. Exhaustion holds for operator inspection; a deployment without
  the adapter records locally, without attempting handoff. Rebuilding
  or releasing any independent work still requires ordinary exact validation
  and authorization, including existing stale recovery when the target moves.

  Set `:integration_window` to an IntegrationWindow policy without
  `:max_batch` and register `delivery_window`. Delivery's existing batch size
  supplies the cap. For ready inventory the request contains the exact
  `scope`, `base`, and ordered `changesets` (id and commit). Reply with that
  scope and base, status `ready`, `available_slots`, and the same ordered
  changesets augmented with trusted `age_ms`, `urgent`, and `components`.
  The launcher reads durable queue age and admission policy. The runtime
  translates ages to the local monotonic clock.

  Set `:speculation` to true and register `progress_speculation_plan`,
  `progress_speculation_claim`, and `progress_speculation_validate`. The
  plan request identifies the exact published candidate, scope, and inventory
  limit. Echo those fields with status `projected`, `base` and `base_tree`
  matching the predecessor's head and tree, `available_slots`, `eligible`
  rows in the delivery_load shape and `completed` IDs. Only include admitted
  successors whose retained commits descend from the projected base. Include
  the predecessor's changes among the projected completed IDs. Keep those IDs
  provisional. Normal admission checks the ready inventory against the
  independently observed target before preparing. With adaptive scheduling, `delivery_window` also accepts those projected
  identities and their exact base.

  The speculative claim and validator receive the scope and exact prepared
  candidate and echo both. The claim durably grants `dispatch` once per
  scope and predecessor head (the candidate's base), recording the exact
  proposed candidate. At grant, recheck that the same predecessor remains
  the exact live pending PR on its original target base. Once claimed,
  subsequent attempts return `claimed`, including after owner restart or an
  uncertain reply. The validator executes locally only for that exact grant.
  It returns status `passed` and an opaque `key` after checking the exact
  detached checkout in a separate validation namespace. Keep all work under
  the launcher deadline, including approved child commands. These operations
  carry no publication, completion or failure-routing authority.
  """
  use Supervisor

  alias SymphonyElixir.{DeliveryBoot, DeliveryLoop, OperatorDeliveryAdapters, OperatorProgressAdapters}
  alias SymphonyElixir.GitHub.{OperatorBatchProgress, OperatorPublication}
  alias SymphonyElixir.IntegrationWindow
  alias SymphonyElixir.{OperatorStaleRecovery, ReleaseMergeJournal, TrustedAdapterCommand}

  @speculation_ops ~w(progress_speculation_plan progress_speculation_claim progress_speculation_validate)

  @doc "Build no default child. Refuse two active delivery drivers."
  @spec child_specs(term(), [Supervisor.child_spec()]) :: {:ok, [Supervisor.child_spec()]} | {:error, atom()}
  def child_specs(config, legacy_children) when is_nil(config), do: {:ok, legacy_children}
  def child_specs(%{enabled: false}, legacy_children), do: {:ok, legacy_children}

  def child_specs(%{enabled: true} = config, []) do
    if valid?(config),
      do: {:ok, [Supervisor.child_spec({__MODULE__, config}, [])]},
      else: {:error, :invalid_operator_delivery_configuration}
  end

  def child_specs(%{enabled: true}, [_ | _]), do: {:error, :conflicting_delivery_drivers}
  def child_specs(_, _), do: {:error, :invalid_operator_delivery_configuration}

  @doc "Start one registered runtime from trusted application settings."
  @spec start_link(map()) :: Supervisor.on_start()
  def start_link(config) do
    if valid?(config),
      do: Supervisor.start_link(__MODULE__, config, name: __MODULE__),
      else: {:error, :invalid_operator_delivery_configuration}
  end

  @impl Supervisor
  def init(config) do
    publication =
      config.settings
      |> Map.take([:repository, :target, :candidate_namespace, :actor_id, :gh_path, :runner, :timeout_ms])
      |> Map.merge(%{journal: config.draft_journal, candidate_ref: config.candidate_ref})
      |> Map.to_list()

    children = [
      {ReleaseMergeJournal, config.merge_journal},
      {OperatorPublication, publication},
      %{id: DeliveryLoop, start: {__MODULE__, :start_loop, [config]}}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc false
  @spec start_loop(map()) :: GenServer.on_start()
  def start_loop(config) do
    with publisher when is_pid(publisher) <- Process.whereis(OperatorPublication),
         journal when is_pid(journal) <- Process.whereis(ReleaseMergeJournal),
         {:ok, {delivery, progress}} <- build(config, publisher) do
      callbacks = %{delivery | load: fn scope, limit -> advance(config, journal, progress, delivery, scope, limit) end}
      DeliveryLoop.start_link(loop_options(config, callbacks))
    else
      _ -> {:error, :operator_delivery_dependencies_unavailable}
    end
  end

  defp advance(config, journal, progress, delivery, scope, limit) do
    exact = wire_scope(scope)

    case request(config, "progress_next", %{"scope" => exact}) do
      {:ok, %{"scope" => ^exact, "status" => "idle"} = reply} when map_size(reply) == 2 ->
        load_ready(config, scope, delivery.load.(scope, limit))

      {:ok, %{"scope" => ^exact, "status" => "ready", "candidate" => json} = reply} when map_size(reply) == 3 ->
        advance_candidate(config, journal, progress, scope, json, limit)

      _ ->
        {:error, :progress_unverified}
    end
  end

  defp load_ready(config, scope, {:ready, %{base: base, eligible: [_ | _]} = summary}) do
    with {:ok, summary} <- with_window(config, scope, summary),
         :ok <- ready_base(config, scope, base) do
      {:ready, summary}
    end
  end

  defp load_ready(_config, _scope, result), do: result

  defp ready_base(%{speculation: true} = config, %{repository: repo, target: target}, base) do
    case config.candidate_ref.base.(repo, target) do
      {:ok, ^base} -> :ok
      _ -> {:error, :ready_base_unverified}
    end
  catch
    _, _ -> {:error, :ready_base_unverified}
  end

  defp ready_base(_config, _scope, _base), do: :ok

  defp with_window(%{integration_window: policy} = config, scope, %{base: base, eligible: [_ | _] = rows} = summary)
       when is_map(policy) do
    exact = wire_scope(scope)
    changes = Enum.map(rows, &%{"id" => &1.id, "commit" => &1.commit})
    params = %{"scope" => exact, "base" => base, "changesets" => changes}

    with {:ok, %{"scope" => ^exact, "base" => ^base, "status" => "ready", "available_slots" => slots, "changesets" => metadata} = reply}
         when map_size(reply) == 5 and is_integer(slots) and slots >= 0 and length(metadata) == length(rows) <-
           scheduling_request(config, "delivery_window", params),
         now = System.monotonic_time(:millisecond),
         enriched = Enum.zip_with(rows, metadata, &window_change(&1, &2, now)),
         true <- Enum.all?(enriched, &is_map/1) do
      {:ok, summary |> Map.put(:available_slots, slots) |> Map.put(:eligible, enriched)}
    else
      _ -> {:error, :window_inventory_unverified}
    end
  end

  defp with_window(_config, _scope, summary), do: {:ok, summary}

  defp window_change(%{id: id, commit: commit} = row, metadata, now) do
    case metadata do
      %{"id" => ^id, "commit" => ^commit, "age_ms" => age, "urgent" => urgent, "components" => components}
      when map_size(metadata) == 5 and is_integer(age) and age >= 0 and is_boolean(urgent) and is_list(components) ->
        Map.merge(row, %{queued_at_ms: now - age, urgent: urgent, components: components})

      _ ->
        :error
    end
  end

  defp advance_candidate(config, journal, progress, scope, json, limit) do
    case decode_candidate(scope, json) do
      {:ok, candidate} -> progress_candidate(config, journal, progress, candidate, json, limit)
      _ -> {:error, :pending_progress}
    end
  end

  defp progress_candidate(config, journal, progress, candidate, json, limit) do
    scope = Map.take(candidate, [:repository, :target])

    case OperatorBatchProgress.tick(config.settings, candidate, journal, progress) do
      {:ok, {:merged, commit}} ->
        finish(config, scope, json, commit)

      {:hold, {:unattributed_failure, evidence}} ->
        request_failure_recovery(config, journal, candidate, json, evidence)

      {:hold, :stale_candidate} ->
        recover_stale(config, journal, progress, scope, json, candidate)

      {:ok, :ready} ->
        project_pending(config, journal, candidate, json, limit)

      {:hold, reason} when reason in [:admission_unverified, :review_unverified_or_merge_not_authorized] ->
        project_pending(config, journal, candidate, json, limit)

      _ ->
        {:error, :pending_progress}
    end
  end

  defp request_failure_recovery(config, journal, candidate, json, evidence) do
    claim = Map.put(candidate, :mode, config.settings.mode)

    case ReleaseMergeJournal.record_recovery(journal, claim, evidence) do
      {:ok, id, :pending} ->
        {:error, maybe_handoff(config, journal, claim, json, id, evidence)}

      result ->
        {:error, recovery_status(result)}
    end
  end

  defp maybe_handoff(config, journal, claim, json, id, evidence) do
    if "progress_recovery" in config.command.operations do
      now = System.system_time(:millisecond)

      case ReleaseMergeJournal.reserve_recovery(journal, claim, evidence, now) do
        {:ok, ^id, :dispatch} -> handoff(config, journal, claim, json, id, evidence)
        result -> recovery_status(result)
      end
    else
      :batch_recovery_recorded
    end
  end

  defp recovery_status({:ok, _id, :backoff}), do: :batch_recovery_waiting
  defp recovery_status({:ok, _id, :exhausted}), do: :batch_recovery_exhausted
  defp recovery_status({:ok, _id, :handed_off}), do: :batch_recovery_handed_off
  defp recovery_status(_), do: :recovery_unverified

  defp handoff(config, journal, claim, json, id, %{run_id: run, attempt: attempt} = evidence) do
    params = %{"candidate" => json, "kind" => "unattributed", "run_id" => run, "attempt" => attempt, "request_id" => id}
    accepted = Map.put(params, "status", "accepted")

    with {:ok, ^accepted} <- request(config, "progress_recovery", params),
         {:ok, ^id, :handed_off} <- ReleaseMergeJournal.acknowledge_recovery(journal, claim, evidence) do
      :batch_recovery_handed_off
    else
      _ -> :batch_recovery_waiting
    end
  end

  defp project_pending(%{speculation: true} = config, journal, candidate, json, limit) do
    predecessor = Map.take(candidate, [:base, :head, :tree])
    {:speculative, predecessor, fn -> project_inventory(config, journal, candidate, json, limit) end}
  end

  defp project_pending(_, _, _, _, _), do: {:error, :pending_progress}

  defp project_inventory(config, journal, candidate, json, limit) do
    %{repository: repo, base: base, head: head, tree: tree} = candidate
    scope = Map.take(candidate, [:repository, :target])
    merge = Map.put(candidate, :mode, :merge)

    with {:ok, :unclaimed} <- ReleaseMergeJournal.lookup(journal, merge),
         {:ok, %{head: ^base, tree: actual_tree}} <- config.candidate_ref.commit.(repo, base),
         true <- sha?(actual_tree),
         {:ok, summary} <- projection(config, candidate, json, limit),
         {:ok, summary} <- with_window(config, scope, summary),
         :ok <- ready_base(config, scope, base),
         {:ok, :unclaimed} <- ReleaseMergeJournal.lookup(journal, merge) do
      actual = %{head: base, tree: actual_tree}
      predecessor = %{base: actual, candidate: %{head: head, tree: tree}}
      {:ok, Map.merge(summary, %{actual_base: actual, predecessor: predecessor})}
    else
      _ -> {:error, :pending_progress}
    end
  catch
    _, _ -> {:error, :pending_progress}
  end

  defp projection(config, %{head: head, tree: tree} = candidate, json, limit) do
    params = %{"scope" => wire_scope(candidate), "candidate" => json, "limit" => limit}

    with {:ok, reply} <- scheduling_request(config, "progress_speculation_plan", params),
         {^params, details} <- Map.split(reply, Map.keys(params)),
         %{"status" => "projected", "base" => ^head, "base_tree" => ^tree, "available_slots" => slots, "eligible" => rows, "completed" => done}
         when map_size(details) == 6 and length(rows) <= limit and length(done) <= 2048 <- details,
         true <- is_integer(slots) and slots >= 0,
         changes = Enum.map(rows, &projected_change/1),
         true <- Enum.all?(changes, &is_map/1) and Enum.uniq_by(changes, & &1.commit) == changes do
      {:ok, %{base: head, base_tree: tree, eligible: changes, completed: MapSet.new(done), available_slots: slots}}
    else
      _ -> {:error, :projection_unverified}
    end
  end

  defp projected_change(%{"id" => id, "commit" => commit, "paths" => paths, "dependencies" => deps, "priority" => priority} = row)
       when map_size(row) == 5 and priority in -1000..1000 and length(paths) <= 2048 and length(deps) <= 128 do
    if sha?(commit), do: %{id: id, commit: commit, paths: paths, dependencies: deps, priority: priority}, else: :error
  end

  defp projected_change(_), do: :error

  defp validate_speculation(config, scope, candidate) do
    wire = Map.new(candidate, fn {key, value} -> {Atom.to_string(key), value} end)
    params = %{"scope" => wire_scope(scope), "candidate" => wire}
    dispatch = Map.put(params, "status", "dispatch")
    claimed = Map.put(params, "status", "claimed")

    case scheduling_request(config, "progress_speculation_claim", params) do
      {:ok, ^dispatch} -> check_speculation(config, scope, candidate, params)
      {:ok, ^claimed} -> {:wait, :already_claimed}
      _ -> {:error, :speculation_unverified}
    end
  end

  defp check_speculation(config, scope, candidate, params) do
    with {:ok, %{"key" => key} = reply} <- scheduling_request(config, "progress_speculation_validate", params),
         true <- reply == Map.merge(params, %{"status" => "passed", "key" => key}) do
      {:ok, %{snapshot: Map.merge(scope, Map.take(candidate, [:base, :head, :tree])), outcome: :passed, key: key}}
    else
      _ -> {:error, :speculation_unverified}
    end
  end

  defp recover_stale(config, journal, progress, scope, json, candidate) do
    if Enum.all?(~w(progress_rebase_plan progress_requeue), &(&1 in config.command.operations)) do
      prove = fn -> OperatorBatchProgress.stale_base(config.settings, candidate, journal, progress) end
      # No new inventory is loaded in this tick, regardless of the outcome.
      case OperatorStaleRecovery.recover(config.settings, wire_scope(scope), json, prove, &request(config, &1, &2)) do
        :requeued -> {:error, :stale_requeued}
        :hold -> {:error, :pending_progress}
      end
    else
      {:error, :pending_progress}
    end
  end

  defp finish(config, scope, json, commit) do
    params = %{"scope" => wire_scope(scope), "candidate" => json, "merge_commit" => commit}

    case request(config, "progress_finish", params) do
      {:ok, %{"status" => "finished"} = reply} ->
        if reply == Map.put(params, "status", "finished"),
          do: {:error, :progress_finished},
          else: {:error, :progress_unverified}

      _ ->
        {:error, :progress_unverified}
    end
  end

  defp decode_candidate(%{repository: repo, target: target}, candidate) do
    case candidate do
      %{"repository" => ^repo, "target" => ^target, "number" => number, "base" => base, "head" => head, "tree" => tree}
      when map_size(candidate) == 6 and is_integer(number) and number in 1..2_147_483_647 ->
        {:ok, %{repository: repo, target: target, number: number, base: base, head: head, tree: tree}}

      _ ->
        {:error, :progress_unverified}
    end
  end

  defp request(config, operation, params) do
    command(config).(config.command, operation, params)
  catch
    _, _ -> {:error, :progress_unverified}
  end

  defp scheduling_request(config, operation, params) do
    # Keep the guarded command's timeout owner alive if the enclosing tick dies.
    tag = make_ref()
    {pid, monitor} = spawn_monitor(fn -> exit({tag, request(config, operation, params)}) end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {^tag, result}} -> result
      {:DOWN, ^monitor, :process, ^pid, _} -> {:error, :scheduling_unverified}
    end
  end

  defp wire_scope(%{repository: repo, target: target}), do: %{"repository" => repo, "target" => target}

  defp build(config, publisher) do
    with {:ok, delivery} <- OperatorDeliveryAdapters.build(Map.put(config.settings, :publication, publisher), config.command, command(config)),
         {:ok, progress} <- OperatorProgressAdapters.build(config.settings, config.command, command(config)),
         {:ok, delivery} <- bind_isolation(config, delivery) do
      {:ok, {bind_scheduling(config, delivery), progress}}
    end
  end

  defp bind_scheduling(config, delivery) do
    delivery = Map.merge(delivery, Map.take(config, [:integration_window]))

    if Map.get(config, :speculation) == true,
      do: Map.put(delivery, :validate_speculative, &validate_speculation(config, &1, &2)),
      else: delivery
  end

  defp bind_isolation(
         %{failure_isolation: %{max_validations: budget, evidence: evidence, record: record} = isolation} = config,
         delivery
       )
       when map_size(isolation) == 3 and budget in 3..64 and is_function(evidence, 2) and is_function(record, 3) do
    with {:ok, validate} <- OperatorDeliveryAdapters.isolation_validator(config.settings) do
      {:ok, Map.put(delivery, :failure_isolation, Map.put(isolation, :validate, validate))}
    end
  end

  defp bind_isolation(config, delivery) do
    if Map.has_key?(config, :failure_isolation),
      do: {:error, :invalid_failure_isolation},
      else: {:ok, delivery}
  end

  defp command(config), do: Map.get(config, :command_runner, &TrustedAdapterCommand.run/3)

  defp loop_options(config, callbacks) do
    scope = Map.take(config.settings, [:repository, :target])
    settings = Map.put(config.delivery, :scope, scope)

    [
      enabled: true,
      settings: settings,
      interval_ms: Map.get(config, :interval_ms, 5_000),
      timeout_ms: Map.get(config, :timeout_ms, 30_000),
      adapters: callbacks
    ]
  end

  defp valid?(
         %{
           enabled: true,
           settings: %{required_check: context, mode: :merge},
           delivery: delivery,
           command: %{operations: operations},
           draft_journal: draft,
           merge_journal: merge,
           candidate_ref: ref
         } = config
       )
       when is_binary(context) and is_map(delivery) and is_list(operations) and is_map(ref) do
    valid_check?(context) and journals?(draft, merge) and candidate_ref?(ref) and
      operations?(operations) and scheduling?(config, operations) and loop_valid?(config)
  end

  defp valid?(_), do: false

  defp operations?(operations) do
    paired = Enum.count(~w(progress_rebase_plan progress_requeue), &(&1 in operations)) in [0, 2]
    "progress_next" in operations and "progress_finish" in operations and paired
  end

  defp scheduling?(config, operations) do
    window?(Map.get(config, :integration_window), Map.get(config.delivery, :batch_size), operations) and
      speculation?(Map.get(config, :speculation, false), operations)
  end

  defp window?(nil, _limit, _operations), do: true

  defp window?(policy, limit, operations) when is_map(policy),
    do: "delivery_window" in operations and IntegrationWindow.valid_policy?(Map.put(policy, :max_batch, limit))

  defp window?(_, _, _), do: false

  defp speculation?(false, _operations), do: true
  defp speculation?(true, operations), do: Enum.all?(@speculation_ops, &(&1 in operations))
  defp speculation?(_, _), do: false

  defp loop_valid?(config) do
    with {:ok, {callbacks, _}} <- build(config, self()),
         {:ok, [_]} <- DeliveryBoot.child_specs([loop_options(config, callbacks)]) do
      true
    else
      _ -> false
    end
  end

  defp valid_check?(context), do: String.valid?(context) and String.trim(context) != ""

  defp journals?(draft, merge), do: path?(draft) and path?(merge) and Path.expand(draft) != Path.expand(merge)

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)

  defp path?(path), do: is_binary(path) and String.starts_with?(path, "/") and not String.contains?(path, <<0>>)

  defp candidate_ref?(adapter) do
    Enum.all?([base: 2, commit: 2, read_ref: 2, claim: 1, create_ref: 1], fn {name, arity} ->
      is_function(Map.get(adapter, name), arity)
    end)
  end
end
