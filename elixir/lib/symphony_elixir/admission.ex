defmodule SymphonyElixir.Admission do
  @moduledoc """
  Opt-in local coordinator for validation admission, separate from agent work.

  Enable with trusted application config `:symphony_elixir, :admission` containing
  `path: absolute_dets_path` and `provider: ProviderModule`. Without this config
  nothing starts. Run one coordinator per journal; this is not a distributed lock.

  The adapter must qualify the exact current head and base, respect the durable
  intent key for idempotent dispatch, and authenticate receipts. A provider may
  return `:missing` only when it can prove no trigger exists for the key. Ambiguity
  holds the lease. The adapter must also fence stale revisions at dispatch where
  the provider permits it. Stored receipts attest historical validation, not
  atomic remote publication; a publisher must enforce the current base itself.
  """

  use GenServer

  @type candidate :: %{repository: String.t(), target: String.t(), head: String.t(), base: String.t()}
  @type key :: String.t()
  @type attempt :: String.t()
  @type receipt :: %{
          key: key(),
          candidate: candidate(),
          attempt: attempt(),
          outcome: :passed | :failed,
          evidence: String.t()
        }

  defmodule Provider do
    @moduledoc """
    Trusted provider boundary; observations are keyed by the locally persisted intent.

    Calls serialize on one coordinator, so adapters must bound all I/O and return
    `:unknown` on a timeout or ambiguous outcome. Never block waiting for a job
    to finish; return the current observation for the next reconciliation.
    """

    alias SymphonyElixir.Admission

    @callback qualify(Admission.candidate()) :: :ready | :waiting | :stale | :rejected | :unknown
    @callback dispatch(Admission.key(), Admission.candidate()) :: {:accepted, Admission.attempt()} | :unknown
    @callback observe(Admission.key(), Admission.candidate()) ::
                :missing | :unknown | {:running, Admission.attempt()} | {:finished, Admission.receipt()}
  end

  @table __MODULE__.Journal

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec submit(candidate()) :: {:ok, key()} | {:error, :invalid_candidate}
  def submit(candidate), do: GenServer.call(__MODULE__, {:submit, candidate})

  @spec status(key()) :: term()
  def status(key), do: GenServer.call(__MODULE__, {:status, key})

  @spec reconcile() :: :ok
  def reconcile, do: GenServer.call(__MODULE__, :reconcile)

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    interval = Keyword.get(opts, :interval_ms, 30_000)
    true = Path.type(path) == :absolute and is_integer(interval) and interval > 0

    # This exact named journal has a single coordinator owner in the node.
    {:ok, table} = :dets.open_file(@table, file: String.to_charlist(path), type: :set, auto_save: :infinity)
    :ok = File.chmod(path, 0o600)

    journal =
      case :dets.lookup(table, :journal) do
        [{:journal, saved}] -> saved
        [] -> %{entries: %{}, queues: %{}}
      end

    state = %{journal: journal, provider: Keyword.fetch!(opts, :provider), table: table, interval: interval}
    schedule(interval)
    {:ok, state}
  end

  @impl true
  def handle_call({:submit, candidate}, _from, state) do
    if valid_candidate?(candidate) do
      key = candidate |> :erlang.term_to_binary() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

      if Map.has_key?(state.journal.entries, key) do
        {:reply, {:ok, key}, state}
      else
        scope = {candidate.repository, candidate.target}
        queues = Map.update(state.journal.queues, scope, [key], &(&1 ++ [key]))
        entries = Map.put(state.journal.entries, key, %{candidate: candidate, phase: :waiting})
        state = persist(state, %{entries: entries, queues: queues})
        {:reply, {:ok, key}, state}
      end
    else
      {:reply, {:error, :invalid_candidate}, state}
    end
  end

  def handle_call({:status, key}, _from, state) do
    {:reply, get_in(state.journal.entries, [key, :phase]) || :unknown, state}
  end

  def handle_call(:reconcile, _from, state), do: {:reply, :ok, advance(state)}

  @impl true
  def handle_info(:reconcile, state) do
    state = advance(state)
    schedule(state.interval)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state), do: :dets.close(state.table)

  @impl true
  def format_status(status), do: Map.drop(status, [:state, :message, :log])

  defp schedule(interval), do: Process.send_after(self(), :reconcile, interval)

  defp advance(state) do
    Enum.reduce(state.journal.queues, state, fn {scope, [key | _]}, acc ->
      %{candidate: candidate, phase: phase} = Map.fetch!(acc.journal.entries, key)
      advance_entry(acc, scope, key, candidate, phase)
    end)
  end

  defp advance_entry(state, scope, key, candidate, :waiting) do
    case state.provider.qualify(candidate) do
      :ready -> state |> phase(key, :intent) |> dispatch(key, candidate)
      kind when kind in [:stale, :rejected] -> finish(state, scope, key, kind)
      _ -> state
    end
  end

  defp advance_entry(state, scope, key, candidate, phase) do
    case state.provider.observe(key, candidate) do
      :missing when phase == :intent -> advance_entry(state, scope, key, candidate, :waiting)
      {:running, attempt} when phase == :intent -> phase(state, key, {:active, attempt})
      {:finished, receipt} -> accept_receipt(state, scope, key, candidate, phase, receipt)
      _ -> state
    end
  end

  defp dispatch(state, key, candidate) do
    case state.provider.dispatch(key, candidate) do
      {:accepted, attempt} -> phase(state, key, {:active, attempt})
      :unknown -> state
    end
  end

  defp accept_receipt(state, scope, key, candidate, phase, receipt) do
    case receipt do
      %{key: ^key, candidate: ^candidate, attempt: attempt, outcome: outcome, evidence: evidence}
      when is_binary(attempt) and byte_size(attempt) > 0 and is_binary(evidence) and byte_size(evidence) > 0 and
             (phase == :intent or phase == {:active, attempt}) and outcome in [:passed, :failed] ->
        finish_receipt(state, scope, key, candidate, receipt)

      _ ->
        state
    end
  end

  defp finish_receipt(state, scope, key, candidate, receipt) do
    case {state.provider.qualify(candidate), receipt.outcome} do
      {kind, _} when kind in [:stale, :rejected] -> finish(state, scope, key, kind)
      {:ready, :passed} -> finish(state, scope, key, {:passed, receipt})
      {_, :failed} -> finish(state, scope, key, :failed)
      _ -> state
    end
  end

  defp phase(state, key, phase) do
    persist(state, put_in(state.journal, [:entries, key, :phase], phase))
  end

  defp finish(state, scope, key, result) do
    [_ | next] = Map.fetch!(state.journal.queues, scope)
    queues = state.journal.queues
    queues = if next == [], do: Map.delete(queues, scope), else: Map.put(queues, scope, next)
    journal = put_in(state.journal, [:entries, key, :phase], result)
    persist(state, %{journal | queues: queues})
  end

  defp persist(state, journal) do
    :ok = :dets.insert(state.table, {:journal, journal})
    :ok = :dets.sync(state.table)
    %{state | journal: journal}
  end

  defp valid_candidate?(%{repository: repository, target: target, head: head, base: base} = candidate) do
    map_size(candidate) == 4 and is_binary(repository) and repository != "" and is_binary(target) and target != "" and
      valid_sha?(head) and valid_sha?(base)
  end

  defp valid_candidate?(_), do: false

  defp valid_sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/, value)
end
