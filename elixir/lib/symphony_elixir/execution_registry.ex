defmodule SymphonyElixir.ExecutionRegistry do
  @moduledoc """
  Serialized admission for trusted, pre-registered execution workers.

  A durable store must expose a consistent load and atomic compare-and-swap.
  Only a fresh reservation authorizes dispatch. Existing or unknown reservations
  require provider reconciliation; expiry never releases capacity. A restart
  reloads all leases but requires fresh heartbeats before issuing any new lease.

  Adapters submit trusted heartbeat snapshots and terminate work outside this
  process. The owner must confirm termination before releasing the exact lease.
  Isolation pools and architecture come from trusted registration, not heartbeat
  data. This module does not provision, submit, cancel, or contact any provider.
  """

  use GenServer

  alias SymphonyElixir.WorkerPlacement

  @type name :: GenServer.server()
  @type worker :: %{placement: WorkerPlacement.worker(), adapter: atom()}
  @type lease :: %{
          id: String.t(),
          worker_id: String.t(),
          adapter: atom(),
          architecture: String.t(),
          isolation_pool: String.t(),
          slots: pos_integer()
        }
  @type entry :: {:active | :released, lease()}
  @type entries :: %{optional(String.t()) => entry()}
  @type options :: %{
          workers: [worker()],
          clock: (-> integer()),
          stale_after_ms: pos_integer(),
          load: (-> {:ok, non_neg_integer(), entries()} | :error),
          compare_and_swap: (non_neg_integer(), entries() -> :ok | :unknown)
        }
  @type result :: {:ok, lease()} | {:hold, atom()} | {:wait, atom()} | {:error, atom()}

  @spec start_link(options()) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @doc "Record a fresh normalized reading from the registered adapter and the same monotonic clock."
  @spec heartbeat(name(), String.t(), atom(), integer(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, :invalid_heartbeat}
  def heartbeat(server, worker_id, adapter, observed_at_ms, free_slots, queue_depth) do
    GenServer.call(server, {:heartbeat, worker_id, adapter, observed_at_ms, free_slots, queue_depth})
  end

  @spec reserve(name(), String.t(), WorkerPlacement.request(), [WorkerPlacement.option()]) :: result()
  def reserve(server, id, request, policy \\ []), do: GenServer.call(server, {:reserve, id, request, policy})

  @spec release(name(), lease()) :: :ok | {:hold, :store_unknown} | {:error, :lease_mismatch}
  def release(server, lease), do: GenServer.call(server, {:release, lease})

  @impl true
  def init(%{workers: workers, clock: clock, stale_after_ms: ttl, load: load, compare_and_swap: cas} = options)
      when is_list(workers) and is_function(clock, 0) and is_integer(ttl) and ttl > 0 and is_function(load, 0) and
             is_function(cas, 2) do
    with {:ok, inventory} <- inventory(workers),
         {:ok, revision, entries} when is_integer(revision) and revision >= 0 and is_map(entries) <- load.(),
         true <- Enum.all?(entries, &valid_entry?(&1, inventory)),
         started_at when is_integer(started_at) <- clock.() do
      {:ok,
       %{
         options: options,
         inventory: inventory,
         readings: %{},
         entries: entries,
         revision: revision,
         held: false,
         started_at: started_at
       }}
    else
      _ -> {:stop, :unverified_execution_registry_state}
    end
  rescue
    _ -> {:stop, :unverified_execution_registry_state}
  end

  def init(_), do: {:stop, :invalid_execution_registry_options}

  @impl true
  def handle_call({:heartbeat, id, adapter, observed, free, queue}, _from, state) do
    case Map.get(state.inventory, id) do
      %{adapter: ^adapter, placement: %{free_slots: capacity}}
      when is_integer(free) and free >= 0 and free <= capacity and is_integer(queue) and queue >= 0 ->
        record_heartbeat(state, id, %{observed: observed, free_slots: free, queue_depth: queue})

      _ ->
        {:reply, {:error, :invalid_heartbeat}, state}
    end
  end

  def handle_call({:reserve, _id, _request, _policy}, _from, %{held: true} = state),
    do: {:reply, {:hold, :store_unknown}, state}

  def handle_call({:reserve, id, request, policy}, _from, state) do
    cond do
      not id?(id) ->
        {:reply, {:error, :invalid_lease_id}, state}

      Map.has_key?(state.entries, id) ->
        {:reply, {:hold, :lease_already_recorded}, state}

      true ->
        place(state, id, request, policy)
    end
  end

  def handle_call({:release, _lease}, _from, %{held: true} = state),
    do: {:reply, {:hold, :store_unknown}, state}

  def handle_call({:release, %{id: id} = lease}, _from, state) do
    case Map.get(state.entries, id) do
      {:active, ^lease} -> persist(state, id, {:released, lease}, :ok)
      {:released, ^lease} -> {:reply, :ok, state}
      _ -> {:reply, {:error, :lease_mismatch}, state}
    end
  end

  def handle_call({:release, _}, _from, state), do: {:reply, {:error, :lease_mismatch}, state}

  defp record_heartbeat(state, id, reading) do
    old = Map.get(state.readings, id)

    if fresh?(state, reading.observed, state.options.clock.()) and (is_nil(old) or reading.observed > old.observed) do
      {:reply, :ok, %{state | readings: Map.put(state.readings, id, reading)}}
    else
      {:reply, {:error, :invalid_heartbeat}, state}
    end
  end

  defp place(state, id, request, policy) do
    now = state.options.clock.()

    used =
      Enum.reduce(state.entries, %{}, fn
        {_id, {:active, lease}}, acc -> Map.update(acc, lease.worker_id, lease.slots, &(&1 + lease.slots))
        _, acc -> acc
      end)

    workers =
      for {worker_id, %{placement: placement}} <- state.inventory,
          reading = Map.get(state.readings, worker_id),
          not is_nil(reading),
          fresh?(state, reading.observed, now) do
        %{placement | free_slots: max(reading.free_slots - Map.get(used, worker_id, 0), 0), queue_depth: reading.queue_depth}
      end

    case WorkerPlacement.choose(request, workers, policy) do
      {:ok, worker} ->
        lease = %{
          id: id,
          worker_id: worker.id,
          adapter: state.inventory[worker.id].adapter,
          architecture: worker.architecture,
          isolation_pool: worker.isolation_pool,
          slots: request.slots
        }

        persist(state, id, {:active, lease}, {:ok, lease})

      other ->
        {:reply, other, state}
    end
  end

  defp persist(state, id, entry, reply) do
    entries = Map.put(state.entries, id, entry)

    case state.options.compare_and_swap.(state.revision, entries) do
      :ok -> {:reply, reply, %{state | entries: entries, revision: state.revision + 1}}
      _ -> {:reply, {:hold, :store_unknown}, %{state | held: true}}
    end
  rescue
    _ -> {:reply, {:hold, :store_unknown}, %{state | held: true}}
  end

  defp fresh?(state, observed, now) do
    is_integer(observed) and is_integer(now) and
      observed >= state.started_at and observed <= now and now - observed < state.options.stale_after_ms
  end

  defp inventory(workers) do
    request = %{architecture: "validate", isolation_pool: "validate", slots: 1}

    if Enum.all?(workers, &registered?/1) do
      placements = Enum.map(workers, & &1.placement)

      case WorkerPlacement.choose(request, placements) do
        {:error, _} -> :error
        _ -> {:ok, Map.new(workers, &{&1.placement.id, &1})}
      end
    else
      :error
    end
  end

  defp registered?(%{placement: %{id: id}, adapter: adapter}), do: id?(id) and is_atom(adapter) and not is_nil(adapter)
  defp registered?(_), do: false

  defp valid_entry?({id, {status, %{id: id, worker_id: worker_id, slots: slots} = lease}}, inventory)
       when status in [:active, :released] and is_integer(slots) and slots > 0 do
    # A retired entry retains its ID tombstone even if the worker has been removed.
    id?(id) and (status == :released or same_worker?(lease, Map.get(inventory, worker_id)))
  end

  defp valid_entry?(_, _), do: false

  defp same_worker?(
         %{adapter: adapter, architecture: arch, isolation_pool: pool, slots: slots},
         %{adapter: adapter, placement: %{architecture: arch, isolation_pool: pool, free_slots: capacity}}
       ),
       do: slots <= capacity

  defp same_worker?(_, _), do: false

  defp id?(id), do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id)
end
