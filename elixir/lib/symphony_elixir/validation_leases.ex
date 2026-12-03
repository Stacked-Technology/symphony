defmodule SymphonyElixir.ValidationLeases do
  @moduledoc """
  Durable, exact-key single-flight leases for the trusted validation coordinator.

  Run one ledger owner on one host and provision its local file in a directory
  inaccessible to workers. Only the coordinator may reserve, start, reconcile
  or supersede a lease; owner IDs identify a single execution attempt, not a
  reusable runner or task ID. Keys come from a trusted input spec. Include the
  command, trust domain and relevant policy in its policy digest. Never submit
  live, security-sensitive or non-deterministic work as deterministic.

  Only a durable `:dispatch` permits execution. After restart, a previously
  dispatched lease must be reconciled using trusted evidence, never restarted
  automatically. A revoked, missing or mismatched receipt is not a cache hit.
  No workers are started or cancelled by this ledger.
  """

  use GenServer

  alias SymphonyElixir.ValidationReuse

  @table __MODULE__

  @type owner :: binary()
  @type lease ::
          {:reserved, owner()}
          | {:queued, owner()}
          | {:running, owner()}
          | {:reconcile, owner()}
          | {:superseded, ValidationReuse.digest()}
          | {:receipt, ValidationReuse.receipt()}

  @doc "Open the coordinator's private ledger, without repairing uncertain state."
  @spec start_link({Path.t(), ValidationReuse.verifier()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args, name: __MODULE__)

  @doc "Reserve an exact deterministic key or return its existing lease or reverified receipt."
  @spec reserve(GenServer.server(), term(), owner(), term()) :: {:ok, lease()} | {:error, term()} | :uncacheable
  def reserve(server, input, owner, observed \\ nil), do: GenServer.call(server, {input, owner, {:reserve, observed}})

  @doc "Read an authenticated completed receipt without reserving or dispatching anything."
  @spec completed_receipt(GenServer.server(), term(), owner(), term()) ::
          {:ok, ValidationReuse.receipt()} | :miss | :uncacheable | {:error, term()}
  def completed_receipt(server, input, owner, observed),
    do: GenServer.call(server, {input, owner, {:completed_receipt, observed}})

  @doc "Give the bound owner permission to dispatch exactly once."
  @spec start(GenServer.server(), term(), owner()) :: {:ok, :dispatch} | {:error, term()} | :uncacheable
  def start(server, input, owner), do: GenServer.call(server, {input, owner, :start})

  @doc "Mark a dispatched owner's execution uncertain (for example, when the worker dies)."
  @spec uncertain(GenServer.server(), term(), owner()) :: {:ok, :reconcile} | {:error, term()} | :uncacheable
  def uncertain(server, input, owner), do: GenServer.call(server, {input, owner, :uncertain})

  @doc "Publish or reconcile a receipt for the same owner and exact trusted evidence."
  @spec complete(GenServer.server(), term(), owner(), term(), term()) ::
          {:ok, :completed} | {:error, term()} | :uncacheable
  def complete(server, input, owner, receipt, observed),
    do: GenServer.call(server, {input, owner, {:complete, receipt, observed}})

  @doc "Retire only a queued lease; its exact replacement must already be reserved."
  @spec supersede(GenServer.server(), term(), owner(), term()) ::
          {:ok, :superseded} | {:error, term()} | :uncacheable
  def supersede(server, input, owner, replacement),
    do: GenServer.call(server, {input, owner, {:supersede, replacement}})

  @impl GenServer
  def init({path, verifier}) do
    with true <- is_binary(path) and String.valid?(path) and Path.type(path) == :absolute,
         true <- is_function(verifier, 1),
         {:ok, table} <- :dets.open_file(@table, file: String.to_charlist(path), type: :set, repair: false) do
      {:ok, %{table: table, verifier: verifier, boot: :crypto.strong_rand_bytes(32)}}
    else
      _ -> {:stop, :validation_ledger_unavailable}
    end
  end

  @impl GenServer
  def handle_call({input, owner, action}, _from, state) do
    result =
      with {:ok, key} <- ValidationReuse.key(input),
           :ok <- valid_owner(owner),
           {:ok, previous} <- read(state, key) do
        apply_action(action, previous, state, {key, input, owner})
      end

    {:reply, result, state}
  end

  defp apply_action({:reserve, _observed}, :absent, state, {key, _input, owner}) do
    persist(state, key, {:queued, owner}, {:reserved, owner})
  end

  defp apply_action({:reserve, observed}, entry, state, {_key, input, _owner}) do
    {:ok, existing(entry, state, input, observed)}
  end

  defp apply_action({:completed_receipt, observed}, {:completed, _owner, receipt}, state, {_key, input, _caller}) do
    if trusted_receipt?(state, input, receipt, observed), do: {:ok, receipt}, else: :miss
  end

  defp apply_action({:completed_receipt, _}, _, _, _), do: :miss

  defp apply_action(:start, {:queued, owner}, state, {key, _input, owner}) do
    persist(state, key, {:running, owner, state.boot}, :dispatch)
  end

  defp apply_action(:uncertain, {:running, owner, _boot}, state, {key, _input, owner}) do
    persist(state, key, {:uncertain, owner}, :reconcile)
  end

  defp apply_action(:uncertain, {:uncertain, owner}, _state, {_key, _input, owner}), do: {:ok, :reconcile}

  defp apply_action({:complete, receipt, observed}, entry, state, {key, input, owner}) do
    if trusted_receipt?(state, input, receipt, observed) do
      record_receipt(entry, state, key, owner, receipt)
    else
      {:error, :invalid_receipt}
    end
  end

  defp apply_action({:supersede, replacement}, {:queued, owner}, state, {key, _input, owner}) do
    with {:ok, next} when next != key <- ValidationReuse.key(replacement),
         {:ok, {:queued, _}} <- read(state, next) do
      persist(state, key, {:superseded, next}, :superseded)
    else
      _ -> {:error, :invalid_replacement}
    end
  end

  defp apply_action(_, _, _, _), do: {:error, :invalid_transition}

  defp existing({:queued, owner}, _state, _input, _observed), do: {:queued, owner}

  defp existing({:running, owner, boot}, %{boot: boot}, _input, _observed), do: {:running, owner}
  defp existing({:running, owner, _boot}, _state, _input, _observed), do: {:reconcile, owner}
  defp existing({:uncertain, owner}, _state, _input, _observed), do: {:reconcile, owner}
  defp existing({:superseded, next}, _state, _input, _observed), do: {:superseded, next}

  defp existing({:completed, owner, receipt}, state, input, observed) do
    if trusted_receipt?(state, input, receipt, observed), do: {:receipt, receipt}, else: {:reconcile, owner}
  end

  defp record_receipt({:running, owner, _boot}, state, key, owner, receipt),
    do: persist(state, key, {:completed, owner, receipt}, :completed)

  defp record_receipt({:uncertain, owner}, state, key, owner, receipt),
    do: persist(state, key, {:completed, owner, receipt}, :completed)

  defp record_receipt({:completed, owner, receipt}, _state, _key, owner, receipt), do: {:ok, :completed}
  defp record_receipt(_, _, _, _, _), do: {:error, :invalid_transition}

  defp trusted_receipt?(state, input, %{proof: proof} = receipt, observed)
       when is_binary(proof) and map_size(receipt) == 4 do
    ValidationReuse.reusable?(input, receipt, observed, state.verifier)
  end

  defp trusted_receipt?(_, _, _, _), do: false

  defp valid_owner(owner) when is_binary(owner) and byte_size(owner) > 0, do: :ok
  defp valid_owner(_), do: {:error, :invalid_owner}

  defp read(state, key) do
    case :dets.lookup(state.table, key) do
      [] -> {:ok, :absent}
      [{^key, {1, entry}}] -> verify_entry(entry)
      _ -> {:error, :validation_ledger_unavailable}
    end
  end

  defp verify_entry({status, value} = entry)
       when status in [:queued, :uncertain, :superseded] and is_binary(value) and byte_size(value) > 0,
       do: {:ok, entry}

  defp verify_entry({:running, owner, boot} = entry) when is_binary(owner) and byte_size(owner) > 0 and is_binary(boot) and byte_size(boot) == 32,
    do: {:ok, entry}

  defp verify_entry({:completed, owner, receipt} = entry) when is_binary(owner) and byte_size(owner) > 0 and is_map(receipt),
    do: {:ok, entry}

  defp verify_entry(_), do: {:error, :validation_ledger_unavailable}

  defp persist(state, key, entry, response) do
    with :ok <- :dets.insert(state.table, {key, {1, entry}}),
         :ok <- :dets.sync(state.table) do
      {:ok, response}
    end
  end
end
