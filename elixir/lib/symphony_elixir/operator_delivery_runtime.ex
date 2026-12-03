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
  settings the normal external launcher behavior is unchanged.
  """
  use Supervisor

  alias SymphonyElixir.{DeliveryBoot, DeliveryLoop, OperatorDeliveryAdapters, OperatorProgressAdapters}
  alias SymphonyElixir.GitHub.{OperatorBatchProgress, OperatorPublication}
  alias SymphonyElixir.{OperatorStaleRecovery, ReleaseMergeJournal, TrustedAdapterCommand}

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
        delivery.load.(scope, limit)

      {:ok, %{"scope" => ^exact, "status" => "ready", "candidate" => json} = reply} when map_size(reply) == 3 ->
        advance_candidate(config, journal, progress, scope, json)

      _ ->
        {:error, :progress_unverified}
    end
  end

  defp advance_candidate(config, journal, progress, scope, json) do
    case decode_candidate(scope, json) do
      {:ok, candidate} -> progress_candidate(config, journal, progress, scope, json, candidate)
      _ -> {:error, :pending_progress}
    end
  end

  defp progress_candidate(config, journal, progress, scope, json, candidate) do
    case OperatorBatchProgress.tick(config.settings, candidate, journal, progress) do
      {:ok, {:merged, commit}} -> finish(config, scope, json, commit)
      {:hold, :stale_candidate} -> recover_stale(config, journal, progress, scope, json, candidate)
      _ -> {:error, :pending_progress}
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

  defp wire_scope(%{repository: repo, target: target}), do: %{"repository" => repo, "target" => target}

  defp build(config, publisher) do
    with {:ok, delivery} <- OperatorDeliveryAdapters.build(Map.put(config.settings, :publication, publisher), config.command, command(config)),
         {:ok, progress} <- OperatorProgressAdapters.build(config.settings, config.command, command(config)),
         {:ok, delivery} <- bind_isolation(config, delivery) do
      {:ok, {delivery, progress}}
    end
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
      operations?(operations) and loop_valid?(config)
  end

  defp valid?(_), do: false

  defp operations?(operations) do
    paired = Enum.count(~w(progress_rebase_plan progress_requeue), &(&1 in operations)) in [0, 2]
    "progress_next" in operations and "progress_finish" in operations and paired
  end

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

  defp path?(path), do: is_binary(path) and String.starts_with?(path, "/") and not String.contains?(path, <<0>>)

  defp candidate_ref?(adapter) do
    Enum.all?([base: 2, commit: 2, read_ref: 2, claim: 1, create_ref: 1], fn {name, arity} ->
      is_function(Map.get(adapter, name), arity)
    end)
  end
end
