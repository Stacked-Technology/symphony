defmodule SymphonyElixir.ManagedValidation do
  @moduledoc """
  Run an exact deterministic validation plan under one durable validation and capacity lease.

  This privileged coordinator takes trusted component policy, scope evidence,
  and an isolated local plan mapped to one registered worker. A job with
  `suites` must cover the entire affected deterministic plan. The coordinator
  runs that plan in canonical order and archives one exact result, including
  per-command terminal evidence. Receipt storage and the durable validation
  ledger independently verify successful receipts.

  Private operator settings can declare `artifact_cache` with a private
  `staging_root` and exact regular file names in `outputs`. Commands get one
  fresh `SYMPHONY_VALIDATION_OUTPUT_DIR` and must finish writing before exit.
  The archive callback receives `artifacts` measured by the coordinator and
  must attest those exact digests. Store, ledger and matching artifact bytes
  are required for a reuse hit. The job's `fresh` flag skips result reuse.

  `tool_cache` with a private `root` and a `:ccache` or `:go` kind gives
  audited tools a shared compiler or dependency cache under their trusted
  input namespace. Each Go suite gets a fresh build and test cache. Grant
  the tool access to its cache and export directories only in a sandbox that
  protects all trusted storage from other commands, workers and credentials.

  An active capacity lease or a running validation lease after a crash must
  be reconciled by the operator. Neither lease is proof of a passing result.
  """

  alias SymphonyElixir.{
    ExecutionRegistry,
    LocalValidationWorker,
    ValidationBuildCache,
    ValidationLeases,
    ValidationReceiptStore,
    ValidationReuse,
    ValidationScope,
    WorkerPlacement
  }

  @type archive_result :: {:ok, :terminal} | {:ok, ValidationReuse.digests(), binary()} | :error
  @type settings :: %{
          optional(:artifact_cache) => ValidationBuildCache.artifacts(),
          optional(:tool_cache) => ValidationBuildCache.tools(),
          registry: ExecutionRegistry.name(),
          validation_leases: GenServer.server(),
          receipt_store: ValidationReceiptStore.t(),
          worker_id: String.t(),
          launch: LocalValidationWorker.plan(),
          archive: (map() -> archive_result()),
          components: map(),
          suites: map(),
          global_paths: [String.t()]
        }
  @type job :: %{
          optional(:suite) => String.t(),
          optional(:suites) => [String.t()],
          optional(:complete) => boolean(),
          optional(:cache_scope) => term(),
          optional(:fresh) => boolean(),
          owner: String.t(),
          candidate: LocalValidationWorker.candidate(),
          changed_paths: [String.t()],
          placement: WorkerPlacement.request(),
          validation_input: map()
        }
  @type result ::
          {:passed, ValidationReuse.receipt()}
          | {:failed, LocalValidationWorker.evidence()}
          | {:wait, atom()}
          | {:hold, atom()}
          | {:error, atom()}

  @spec run(settings(), job()) :: result()
  def run(
        %{
          registry: _,
          validation_leases: _,
          receipt_store: %ValidationReceiptStore{},
          worker_id: _,
          launch: _
        } = settings,
        job
      ) do
    with {:ok, suites} <- eligible(settings, job),
         {:ok, cache} <- ValidationBuildCache.plan(settings, job),
         {:ok, input, key} <- bound_input(settings.launch, job, suites, cache),
         {:ok, lease} <- ExecutionRegistry.reserve(settings.registry, job.owner, job.placement, cloud_burst: false) do
      plan = %{job: job, suites: suites, cache: cache, input: input, key: key, lease: lease}
      route(settings, plan)
    end
  catch
    :exit, _ -> {:hold, :coordinator_unknown}
  end

  def run(_, _), do: {:error, :invalid_job}

  defp eligible(
         %{components: components, suites: suites, global_paths: global, archive: archive},
         %{
           owner: owner,
           candidate: %{head: _, tree: _},
           changed_paths: paths,
           placement: %{architecture: architecture, isolation_pool: pool, slots: 1},
           validation_input: %{architecture: architecture, inputs: inputs}
         } = job
       )
       when is_binary(owner) and byte_size(owner) in 1..256 and
              is_binary(pool) and is_map(inputs) and is_function(archive, 1) do
    case ValidationScope.select(paths, components, suites, global) do
      {:selected, %{suites: selected, reuse_candidates: candidates}} ->
        requested_suites(job, selected, candidates)

      {:all, _} ->
        {:error, :full_validation_required}
    end
  end

  defp eligible(_, _), do: {:error, :invalid_job}

  defp requested_suites(%{suite: suite} = job, selected, candidates)
       when is_binary(suite) and not is_map_key(job, :suites) do
    if suite in candidates and (Map.get(job, :complete) != true or selected == [suite]),
      do: {:ok, [suite]},
      else: {:error, :suite_not_eligible}
  end

  defp requested_suites(%{suites: [_ | _] = requested} = job, selected, selected)
       when is_integer(length(requested)) and not is_map_key(job, :suite) do
    if Enum.sort(requested) == selected, do: {:ok, selected}, else: {:error, :suite_not_eligible}
  end

  defp requested_suites(_, _, _), do: {:error, :suite_not_eligible}

  defp bound_input(%{commands: commands}, job, suites, cache) when is_map(commands) do
    with true <- verified_snapshot?(job.candidate),
         {:ok, ordered} <- ordered_commands(suites, commands) do
      scope = command_scope(ordered, job.placement.isolation_pool)
      source = {job.candidate.head, job.candidate.tree}

      inputs =
        cache
        |> ValidationBuildCache.bind(job.validation_input.inputs)
        |> Map.merge(%{
          "symphony.exact-source" => digest_term(source),
          "symphony.exact-command" => digest_term(scope)
        })

      input = %{job.validation_input | inputs: inputs}

      case ValidationReuse.key(input) do
        {:ok, key} -> {:ok, input, key}
        :uncacheable -> {:error, :invalid_validation_input}
      end
    else
      _ -> {:error, :invalid_validation_input}
    end
  end

  defp bound_input(_, _, _, _), do: {:error, :invalid_validation_input}

  defp ordered_commands(suites, commands) do
    ordered = Enum.map(suites, &{&1, Map.get(commands, &1)})

    if Enum.all?(ordered, fn
         {_, {exe, argv}} -> is_binary(exe) and is_integer(length(argv))
         _ -> false
       end),
       do: {:ok, ordered},
       else: :error
  end

  defp command_scope([{suite, {exe, argv}}], pool), do: {suite, exe, argv, pool}
  defp command_scope(commands, pool), do: {:suites, commands, pool}

  defp route(%{worker_id: worker} = settings, %{lease: %{worker_id: worker, adapter: :local_validation}} = plan) do
    cached = ValidationBuildCache.fetch(plan.cache, settings.receipt_store, plan.input, Map.get(plan.job, :fresh, false))

    case completed_receipt(settings, plan, cached) do
      {:ok, receipt} -> release(settings, plan, {:passed, receipt})
      :miss -> prepare_execution(settings, plan, cached)
    end
  end

  defp route(settings, plan), do: release(settings, plan, {:error, :local_worker_mismatch})

  defp completed_receipt(settings, plan, {:ok, receipt}) do
    case ValidationLeases.completed_receipt(settings.validation_leases, plan.input, plan.job.owner, receipt.artifacts) do
      {:ok, ^receipt} -> {:ok, receipt}
      _ -> :miss
    end
  end

  defp completed_receipt(_, _, _), do: :miss

  defp prepare_execution(settings, plan, cached) do
    case ValidationBuildCache.start(plan.cache) do
      {:ok, staging, bindings} ->
        reserve_validation(settings, Map.merge(plan, %{staging: staging, bindings: bindings}), cached)

      _ ->
        release(settings, plan, {:hold, :cache_unavailable})
    end
  end

  defp reserve_validation(settings, plan, cached) do
    observed =
      case cached do
        {:ok, receipt} -> receipt.artifacts
        _ -> nil
      end

    case ValidationLeases.reserve(settings.validation_leases, plan.input, plan.job.owner, observed) do
      {:ok, {:reserved, _owner}} ->
        start(settings, plan)

      {:ok, {:receipt, receipt}} when cached == {:ok, receipt} ->
        release(settings, plan, {:passed, receipt})

      {:ok, _existing} ->
        release(settings, plan, {:hold, :validation_already_claimed})

      _ ->
        # A reservation write may have committed. No execution was attempted.
        release(settings, plan, {:hold, :validation_unavailable})
    end
  end

  defp start(settings, plan) do
    case ValidationLeases.start(settings.validation_leases, plan.input, plan.job.owner) do
      {:ok, :dispatch} ->
        perform(settings, plan)

      _ ->
        # An ambiguous dispatch must be reconciled, not restarted or released.
        hold(settings, plan, :dispatch_unknown)
    end
  end

  defp perform(settings, plan) do
    case execute_suites(settings.launch, plan.job.candidate, plan.suites, plan.bindings) do
      {:ok, evidence} -> finish_pass(settings, plan, evidence)
      {:failed, evidence, failed} -> finish_failure(settings, plan, evidence, failed)
      :unknown -> hold(settings, plan, :execution_unknown)
    end
  end

  defp execute_suites(launch, candidate, suites, bindings) do
    suites
    |> Enum.reduce_while([], fn suite, evidence ->
      environment = ValidationBuildCache.command_environment(bindings, suite)

      case LocalValidationWorker.run(launch, candidate, suite, environment) do
        {:ok, result} -> {:cont, [result | evidence]}
        {:failed, result} -> {:halt, {:failed, [result | evidence], result}}
        _ -> {:halt, :unknown}
      end
    end)
    |> case do
      {:failed, evidence, failed} -> {:failed, aggregate(suites, evidence), failed}
      :unknown -> :unknown
      evidence -> {:ok, aggregate(suites, evidence)}
    end
  end

  defp aggregate([_suite], [evidence]), do: evidence

  defp aggregate(suites, [%{candidate: candidate} | _] = evidence),
    do: %{candidate: candidate, selected: suites, suites: Enum.reverse(evidence)}

  defp finish_pass(settings, plan, evidence) do
    with {:ok, artifacts} <- ValidationBuildCache.collect(plan.cache, plan.staging, settings.receipt_store),
         {:ok, observed, proof} <- archive(settings, plan, :passed, evidence, artifacts),
         true <- is_nil(artifacts) or observed == artifacts,
         receipt = %{key: plan.key, outcome: :passed, artifacts: observed, proof: proof},
         {:ok, _} <- ValidationReceiptStore.put(settings.receipt_store, plan.input, observed, receipt),
         {:ok, :completed} <- ValidationLeases.complete(settings.validation_leases, plan.input, plan.job.owner, receipt, observed) do
      release(settings, plan, {:passed, receipt})
    else
      _ -> hold(settings, plan, :receipt_unknown)
    end
  end

  defp finish_failure(settings, plan, evidence, failed) do
    case archive(settings, plan, :failed, evidence, nil) do
      {:ok, :terminal} ->
        # The successful-receipt-only lease ledger must never cache this result.
        # Keep its exact dispatch held rather than run the defective suite again.
        case ValidationLeases.uncertain(settings.validation_leases, plan.input, plan.job.owner) do
          {:ok, :reconcile} -> release(settings, plan, {:failed, failed})
          _ -> {:hold, :receipt_unknown}
        end

      _ ->
        hold(settings, plan, :receipt_unknown)
    end
  end

  defp archive(settings, plan, outcome, evidence, artifacts) do
    request = %{key: plan.key, lease: plan.lease, outcome: outcome, evidence: evidence}
    request = if artifacts, do: Map.merge(request, %{input: plan.input, artifacts: artifacts}), else: request
    settings.archive.(request)
  rescue
    _ -> :error
  end

  defp release(settings, plan, result) do
    if Map.get(plan, :staging), do: File.rm_rf(plan.staging)

    case ExecutionRegistry.release(settings.registry, plan.lease) do
      :ok -> result
      _ -> {:hold, :capacity_unknown}
    end
  end

  defp hold(settings, plan, reason) do
    ValidationLeases.uncertain(settings.validation_leases, plan.input, plan.job.owner)
    {:hold, reason}
  end

  defp verified_snapshot?(%{head: head, tree: tree}) do
    Enum.all?([head, tree], &(is_binary(&1) and Regex.match?(~r/\A[0-9a-f]{40}\z/, &1)))
  end

  defp digest_term(term), do: term |> :erlang.term_to_binary(minor_version: 2) |> ValidationReuse.digest()
end
