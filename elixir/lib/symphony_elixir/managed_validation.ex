defmodule SymphonyElixir.ManagedValidation do
  @moduledoc """
  Run one exact deterministic suite under a durable validation and capacity lease.

  This privileged coordinator takes trusted component policy, scope evidence,
  and an isolated local plan mapped to one registered worker. It never retries,
  uses a cloud worker, or releases capacity for an uncertain dispatch. The
  archive callback acknowledges authoritative terminal evidence for this exact
  execution and, on success, authenticates an exact artifact receipt. Receipt
  storage and the validation ledger independently verify successful receipts.

  An active capacity lease or a running validation lease after a crash must
  be reconciled by the operator. Neither lease is proof of a passing result.
  """

  alias SymphonyElixir.{
    ExecutionRegistry,
    LocalValidationWorker,
    ValidationLeases,
    ValidationReceiptStore,
    ValidationReuse,
    ValidationScope,
    WorkerPlacement
  }

  @type archive_result :: {:ok, :terminal} | {:ok, ValidationReuse.digests(), binary()} | :error
  @type settings :: %{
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
          owner: String.t(),
          candidate: LocalValidationWorker.candidate(),
          changed_paths: [String.t()],
          suite: String.t(),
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
    with :ok <- eligible(settings, job),
         {:ok, input, key} <- bound_input(settings.launch, job),
         {:ok, lease} <- ExecutionRegistry.reserve(settings.registry, job.owner, job.placement, cloud_burst: false) do
      route(settings, job, input, key, lease)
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
           suite: suite,
           placement: %{architecture: architecture, isolation_pool: pool, slots: 1},
           validation_input: %{architecture: architecture, inputs: inputs}
         }
       )
       when is_binary(owner) and byte_size(owner) in 1..256 and
              is_binary(suite) and is_binary(pool) and is_map(inputs) and is_function(archive, 1) do
    case ValidationScope.select(paths, components, suites, global) do
      {:selected, %{reuse_candidates: candidates}} ->
        if suite in candidates, do: :ok, else: {:error, :suite_not_eligible}

      {:all, _} ->
        {:error, :full_validation_required}
    end
  end

  defp eligible(_, _), do: {:error, :invalid_job}

  defp bound_input(%{commands: commands}, job) when is_map(commands) do
    with {:ok, {exe, argv}} <- Map.fetch(commands, job.suite),
         true <- verified_snapshot?(job.candidate) do
      scope = {job.suite, exe, argv, job.placement.isolation_pool}
      source = {job.candidate.head, job.candidate.tree}

      inputs =
        Map.merge(job.validation_input.inputs, %{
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

  defp bound_input(_, _), do: {:error, :invalid_validation_input}

  defp route(%{worker_id: worker} = settings, job, input, key, %{worker_id: worker, adapter: :local_validation} = lease) do
    case ValidationLeases.reserve(settings.validation_leases, input, job.owner) do
      {:ok, {:reserved, _owner}} ->
        start(settings, job, input, key, lease)

      {:ok, _existing} ->
        release(settings, lease, {:hold, :validation_already_claimed})

      _ ->
        # A reservation write may have committed. No execution was attempted.
        release(settings, lease, {:hold, :validation_unavailable})
    end
  end

  defp route(settings, _job, _input, _key, lease),
    do: release(settings, lease, {:error, :local_worker_mismatch})

  defp start(settings, job, input, key, lease) do
    case ValidationLeases.start(settings.validation_leases, input, job.owner) do
      {:ok, :dispatch} ->
        perform(settings, job, input, key, lease)

      _ ->
        # An ambiguous dispatch must be reconciled, not restarted or released.
        hold(settings, job, input, :dispatch_unknown)
    end
  end

  defp perform(settings, job, input, key, lease) do
    case LocalValidationWorker.run(settings.launch, job.candidate, job.suite) do
      {:ok, evidence} -> finish_pass(settings, job, input, key, lease, evidence)
      {:failed, evidence} -> finish_failure(settings, job, input, key, lease, evidence)
      _ -> hold(settings, job, input, :execution_unknown)
    end
  end

  defp finish_pass(settings, job, input, key, lease, evidence) do
    with {:ok, observed, proof} <- archive(settings, key, lease, :passed, evidence),
         receipt = %{key: key, outcome: :passed, artifacts: observed, proof: proof},
         {:ok, _} <- ValidationReceiptStore.put(settings.receipt_store, input, observed, receipt),
         {:ok, :completed} <- ValidationLeases.complete(settings.validation_leases, input, job.owner, receipt, observed) do
      release(settings, lease, {:passed, receipt})
    else
      _ -> hold(settings, job, input, :receipt_unknown)
    end
  end

  defp finish_failure(settings, job, input, key, lease, evidence) do
    case archive(settings, key, lease, :failed, evidence) do
      {:ok, :terminal} ->
        # The successful-receipt-only lease ledger must never cache this result.
        # Keep its exact dispatch held rather than run the defective suite again.
        case ValidationLeases.uncertain(settings.validation_leases, input, job.owner) do
          {:ok, :reconcile} -> release(settings, lease, {:failed, evidence})
          _ -> {:hold, :receipt_unknown}
        end

      _ ->
        hold(settings, job, input, :receipt_unknown)
    end
  end

  defp archive(settings, key, lease, outcome, evidence) do
    settings.archive.(%{key: key, lease: lease, outcome: outcome, evidence: evidence})
  rescue
    _ -> :error
  end

  defp release(settings, lease, result) do
    case ExecutionRegistry.release(settings.registry, lease) do
      :ok -> result
      _ -> {:hold, :capacity_unknown}
    end
  end

  defp hold(settings, job, input, reason) do
    ValidationLeases.uncertain(settings.validation_leases, input, job.owner)
    {:hold, reason}
  end

  defp verified_snapshot?(%{head: head, tree: tree}) do
    Enum.all?([head, tree], &(is_binary(&1) and Regex.match?(~r/\A[0-9a-f]{40}\z/, &1)))
  end

  defp digest_term(term), do: term |> :erlang.term_to_binary(minor_version: 2) |> ValidationReuse.digest()
end
