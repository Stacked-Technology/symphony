defmodule SymphonyElixir.WorkerPlacement do
  @moduledoc """
  Choose a worker from normalized, trusted inventory without reserving capacity
  or contacting an execution provider.

  Providers report eligible architecture, isolation pool, free slots, queue
  depth, cost score and cache hints. The caller owns inventory freshness,
  admission, and the reservation of the selected slot. A cache hint affects
  placement only and is never validation evidence.

  Compare workers within the local tier first. If no local worker can serve
  the request, opt-in cloud bursting considers cloud workers. Jobs and workers
  must share the exact isolation pool; public and private capacity must not
  be placed in a shared pool.
  """

  @type request :: %{
          required(:architecture) => String.t(),
          required(:isolation_pool) => String.t(),
          required(:slots) => pos_integer(),
          optional(:cache_key) => String.t()
        }
  @type worker :: %{
          required(:id) => String.t(),
          required(:tier) => :local | :cloud,
          required(:architecture) => String.t(),
          required(:isolation_pool) => String.t(),
          required(:free_slots) => non_neg_integer(),
          required(:queue_depth) => non_neg_integer(),
          required(:cost_score) => non_neg_integer(),
          optional(:cache_keys) => [String.t()]
        }
  @type option ::
          {:cloud_burst, boolean()}
          | {:cost_weight, non_neg_integer()}
          | {:queue_weight, non_neg_integer()}
          | {:cache_miss_weight, non_neg_integer()}

  @doc """
  Select one worker, wait for eligible capacity, or reject invalid input.

  Lower scores are better. Defaults: 1 point per cost-score unit, 1 per
  queued job, 1 for a requested cache miss. Configure weights to reflect
  repository policy. Ties are resolved by the worker's stable ID.
  """
  @spec choose(request(), [worker()], [option()]) ::
          {:ok, worker()} | {:wait, :no_eligible_worker} | {:error, :invalid_placement_input}
  def choose(request, workers, opts \\ []) do
    with true <- valid_request?(request),
         true <- is_list(workers) and Enum.all?(workers, &valid_worker?/1),
         true <- Enum.uniq_by(workers, & &1.id) == workers,
         {:ok, policy} <- parse_policy(opts) do
      by_tier =
        workers
        |> Enum.filter(&eligible?(&1, request))
        |> Enum.group_by(& &1.tier)

      case {Map.get(by_tier, :local, []), policy.cloud_burst} do
        {[], true} -> best(Map.get(by_tier, :cloud, []), request, policy)
        {local, _} -> best(local, request, policy)
      end
    else
      _ -> {:error, :invalid_placement_input}
    end
  end

  defp parse_policy(opts) do
    defaults = %{cloud_burst: false, cost_weight: 1, queue_weight: 1, cache_miss_weight: 1}

    if Keyword.keyword?(opts) and Enum.all?(opts, &valid_option?/1) and
         Enum.uniq_by(opts, &elem(&1, 0)) == opts,
       do: {:ok, Map.merge(defaults, Map.new(opts))},
       else: :error
  end

  defp valid_option?({:cloud_burst, value}), do: is_boolean(value)

  defp valid_option?({key, value}) when key in [:cost_weight, :queue_weight, :cache_miss_weight],
    do: non_negative?(value)

  defp valid_option?(_), do: false

  defp valid_request?(%{architecture: arch, isolation_pool: pool, slots: slots} = request) do
    name?(arch) and name?(pool) and is_integer(slots) and slots > 0 and
      (not Map.has_key?(request, :cache_key) or name?(request.cache_key))
  end

  defp valid_request?(_), do: false

  defp valid_worker?(%{id: id, tier: tier, architecture: arch, isolation_pool: pool} = worker) do
    keys = Map.get(worker, :cache_keys, [])

    name?(id) and tier in [:local, :cloud] and name?(arch) and name?(pool) and
      Enum.all?([:free_slots, :queue_depth, :cost_score], &non_negative?(Map.get(worker, &1))) and
      is_list(keys) and Enum.all?(keys, &name?/1)
  end

  defp valid_worker?(_), do: false

  defp eligible?(worker, request) do
    worker.architecture == request.architecture and
      worker.isolation_pool == request.isolation_pool and
      worker.free_slots >= request.slots
  end

  defp best([], _request, _policy), do: {:wait, :no_eligible_worker}

  defp best(workers, request, policy) do
    {:ok, Enum.min_by(workers, &{score(&1, request, policy), &1.id})}
  end

  defp score(worker, request, policy) do
    cache_key = Map.get(request, :cache_key)
    miss? = cache_key != nil and cache_key not in Map.get(worker, :cache_keys, [])
    cache_cost = if miss?, do: policy.cache_miss_weight, else: 0
    worker.cost_score * policy.cost_weight + worker.queue_depth * policy.queue_weight + cache_cost
  end

  defp name?(value), do: is_binary(value) and value != ""
  defp non_negative?(value), do: is_integer(value) and value >= 0
end
