defmodule SymphonyElixir.ReleaseMergeJournal do
  @moduledoc """
  Durable write claims for the single trusted release coordinator.

  A caller must claim before issuing a GitHub merge. Only `{:ok, :dispatch}`
  authorizes one call. A claim never expires: a restart, timeout, or missing
  remote receipt permits readback only. A different target, revision or merge
  mode cannot obtain another claim for the same GitHub pull request.

  Keep the file on the trusted coordinator's durable storage and use one owner
  process on one host. The journal performs no network I/O. Confirmation data
  must come from the trusted GitHub readback, not from the candidate or worker.
  """

  use GenServer

  alias SymphonyElixir.GitHub.BranchName

  @table __MODULE__
  @recovery_attempts 3
  @recovery_backoff_ms {15_000, 60_000, 0}
  @type candidate :: %{
          optional(:mode) => :squash | :merge,
          repository: String.t(),
          target: String.t(),
          number: pos_integer(),
          head: String.t(),
          base: String.t(),
          tree: String.t()
        }
  @type evidence :: %{
          repository: String.t(),
          target: String.t(),
          number: pos_integer(),
          head: String.t(),
          tree: String.t(),
          parents: [String.t()],
          merge_commit: String.t(),
          merged: true
        }
  @type failure :: {:error, atom()}
  @type state :: :unclaimed | :uncertain | {:confirmed, String.t()}
  @type recovery_evidence :: %{run_id: pos_integer(), attempt: pos_integer()}
  @type recovery_status :: :pending | :handed_off

  @doc "Persist a bounded, exact recovery request without taking or clearing a merge claim."
  @spec record_recovery(GenServer.server(), candidate(), recovery_evidence()) ::
          {:ok, String.t(), recovery_status()} | failure()
  def record_recovery(server, candidate, evidence), do: GenServer.call(server, {:recover, candidate, evidence, :record})

  @doc "Read back one exact request from the operator's durable recovery outbox."
  @spec lookup_recovery(GenServer.server(), candidate(), recovery_evidence()) ::
          {:ok, String.t(), recovery_status()} | {:ok, :not_found} | failure()
  def lookup_recovery(server, candidate, evidence), do: GenServer.call(server, {:recover, candidate, evidence, :lookup})

  @doc "Reserve a bounded handoff attempt before sending; cooldown and exhaustion survive restart."
  @spec reserve_recovery(GenServer.server(), candidate(), recovery_evidence(), non_neg_integer()) ::
          {:ok, String.t(), :dispatch | :backoff | :exhausted | :handed_off} | failure()
  def reserve_recovery(server, candidate, evidence, now), do: GenServer.call(server, {:recover, candidate, evidence, {:reserve, now}})

  @doc "Record a verified handoff acknowledgement for the same request."
  @spec acknowledge_recovery(GenServer.server(), candidate(), recovery_evidence()) ::
          {:ok, String.t(), recovery_status()} | failure()
  def acknowledge_recovery(server, candidate, evidence), do: GenServer.call(server, {:recover, candidate, evidence, :acknowledge})

  @doc "Start the sole journal owner and reject automatic repair on uncertain storage."
  @spec start_link(Path.t()) :: GenServer.on_start()
  def start_link(path), do: GenServer.start_link(__MODULE__, path, name: __MODULE__)

  @doc "Persist one write claim before permitting a request."
  @spec claim(GenServer.server(), candidate()) :: {:ok, :dispatch | :reconcile} | failure()
  def claim(server, candidate), do: GenServer.call(server, {:claim, candidate})

  @doc "Inspect a claim without permitting a write."
  @spec lookup(GenServer.server(), candidate()) :: {:ok, state()} | failure()
  def lookup(server, candidate), do: GenServer.call(server, {:lookup, candidate})

  @doc "Persist an authenticated readback with exact target, head, ordered parents and tree."
  @spec confirm(GenServer.server(), candidate(), evidence()) :: {:ok, String.t()} | failure()
  def confirm(server, candidate, evidence), do: GenServer.call(server, {:confirm, candidate, evidence})

  @impl GenServer
  def init(path) do
    with true <- is_binary(path) and String.valid?(path) and Path.type(path) == :absolute,
         {:ok, table} <- :dets.open_file(@table, file: String.to_charlist(path), type: :set, repair: false) do
      {:ok, table}
    else
      _ -> {:stop, :merge_journal_unavailable}
    end
  end

  @impl GenServer
  def handle_call({:lookup, input}, _from, table) do
    result =
      with {:ok, identity} <- identity(input) do
        read(table, slot(identity), identity)
      end

    {:reply, result, table}
  end

  def handle_call({:claim, input}, _from, table) do
    result =
      with {:ok, candidate} <- identity(input) do
        slot = slot(candidate)

        case read(table, slot, candidate) do
          {:ok, :unclaimed} -> persist(:dets.insert_new(table, {slot, {1, candidate, :uncertain}}), table, :dispatch)
          {:ok, _existing} -> {:ok, :reconcile}
          error -> error
        end
      end

    {:reply, result, table}
  end

  def handle_call({:confirm, input, evidence}, _from, table) do
    result =
      with {:ok, candidate} <- identity(input),
           {:ok, commit} <- confirm_evidence(candidate, evidence) do
        save_confirmation(table, candidate, commit)
      end

    {:reply, result, table}
  end

  def handle_call({:recover, input, evidence, operation}, _from, table) do
    result =
      with {:ok, candidate} <- identity(input),
           {:ok, run, attempt} <- recovery_evidence(evidence),
           :ok <- recovery_allowed(table, candidate, operation) do
        recovery(table, candidate, run, attempt, operation)
      end

    {:reply, result, table}
  end

  defp recovery_allowed(_table, _candidate, :lookup), do: :ok

  defp recovery_allowed(table, candidate, _operation) do
    case read(table, slot(candidate), candidate) do
      {:ok, :unclaimed} -> :ok
      _ -> {:error, :merge_claim_not_clear}
    end
  end

  defp recovery_evidence(%{run_id: run, attempt: attempt} = evidence)
       when map_size(evidence) == 2 and run in 1..9_007_199_254_740_991 and attempt in 1..2_147_483_647,
       do: {:ok, run, attempt}

  defp recovery_evidence(_), do: {:error, :invalid_recovery_evidence}

  defp recovery(table, candidate, run, attempt, operation) do
    key = {:recovery, candidate, run, attempt}
    id = :crypto.hash(:sha256, :erlang.term_to_binary(key, [:deterministic])) |> Base.encode16(case: :lower)

    case :dets.lookup(table, key) do
      [] -> init_recovery(table, key, id, operation)
      [{^key, record}] -> progress_recovery(table, key, id, record, operation)
    end
  end

  defp init_recovery(_table, _key, _id, :lookup), do: {:ok, :not_found}
  defp init_recovery(table, key, id, :record), do: save_recovery(table, key, id, {1, :pending, 0, 0}, :pending)
  defp init_recovery(_table, _key, _id, _operation), do: {:error, :recovery_not_found}

  defp progress_recovery(table, key, id, {1, :pending, used, next}, {:reserve, now})
       when used in 0..@recovery_attempts and is_integer(next) and next >= 0 and is_integer(now) and now >= 0 do
    cond do
      used == @recovery_attempts ->
        {:ok, id, :exhausted}

      now < next ->
        {:ok, id, :backoff}

      true ->
        after_wait = now + elem(@recovery_backoff_ms, used)
        save_recovery(table, key, id, {1, :pending, used + 1, after_wait}, :dispatch)
    end
  end

  defp progress_recovery(table, key, id, {1, :pending, used, next}, :acknowledge)
       when used in 1..@recovery_attempts and is_integer(next) and next >= 0,
       do: save_recovery(table, key, id, {1, :handed_off, used, next}, :handed_off)

  defp progress_recovery(_table, _key, _id, {1, :pending, 0, 0}, :acknowledge), do: {:error, :recovery_not_dispatched}

  defp progress_recovery(_table, _key, id, {1, :pending, used, next}, operation)
       when used in 0..@recovery_attempts and is_integer(next) and next >= 0 and operation in [:record, :lookup],
       do: {:ok, id, :pending}

  defp progress_recovery(_table, _key, id, {1, :handed_off, used, next}, _operation)
       when used in 1..@recovery_attempts and is_integer(next) and next >= 0,
       do: {:ok, id, :handed_off}

  defp progress_recovery(_table, _key, _id, _record, _operation), do: {:error, :merge_journal_unavailable}

  defp save_recovery(table, key, id, record, result) do
    case persist(:dets.insert(table, {key, record}), table, result) do
      {:ok, ^result} -> {:ok, id, result}
      error -> error
    end
  end

  defp read(table, slot, candidate) do
    case :dets.lookup(table, slot) do
      [] -> {:ok, :unclaimed}
      [{^slot, {1, ^candidate, :uncertain}}] -> {:ok, :uncertain}
      [{^slot, {1, ^candidate, {:confirmed, commit}}}] -> read_confirmed(commit)
      [{^slot, {1, %{} = _other, _state}}] -> {:error, :merge_attempt_conflict}
      _ -> {:error, :merge_journal_unavailable}
    end
  end

  defp read_confirmed(commit) do
    if sha?(commit), do: {:ok, {:confirmed, commit}}, else: {:error, :merge_journal_unavailable}
  end

  defp save_confirmation(table, candidate, commit) do
    slot = slot(candidate)

    case read(table, slot, candidate) do
      {:ok, :uncertain} -> persist(:dets.insert(table, {slot, {1, candidate, {:confirmed, commit}}}), table, commit)
      {:ok, {:confirmed, ^commit}} -> {:ok, commit}
      {:ok, {:confirmed, _other}} -> {:error, :merge_evidence_conflict}
      {:ok, :unclaimed} -> {:error, :merge_attempt_not_found}
      error -> error
    end
  end

  defp persist(written, table, result) do
    with true <- written in [:ok, true], :ok <- :dets.sync(table) do
      {:ok, result}
    else
      _ -> {:error, :merge_journal_unavailable}
    end
  end

  defp identity(%{repository: repo, target: target, number: number, head: head, base: base, tree: tree} = input)
       when is_integer(number) and number > 0 do
    with {:ok, repo} <- repository(repo),
         mode when mode in [:squash, :merge] <- Map.get(input, :mode, :squash),
         true <- BranchName.valid?(target) and sha?(head) and sha?(base) and sha?(tree) and base != head do
      {:ok, %{repository: repo, target: target, number: number, head: head, base: base, tree: tree, mode: mode}}
    else
      _ -> {:error, :invalid_merge_attempt}
    end
  end

  defp identity(_), do: {:error, :invalid_merge_attempt}

  defp repository(value) do
    if is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_.-]+\z/, value) do
      {:ok, String.downcase(value)}
    else
      {:error, :invalid_repository}
    end
  end

  defp slot(%{repository: repo, number: number}), do: {repo, number}

  defp confirm_evidence(%{repository: repo, target: target, number: number, head: head, tree: tree} = candidate, evidence) do
    with %{repository: reported, target: ^target, number: ^number, head: ^head, tree: ^tree} <- evidence,
         %{parents: parents, merge_commit: commit, merged: true} <- evidence,
         {:ok, ^repo} <- repository(reported),
         true <- expected_parents(candidate) == parents and sha?(commit) and commit != candidate.base do
      {:ok, commit}
    else
      _ -> {:error, :invalid_merge_evidence}
    end
  end

  defp expected_parents(%{mode: :squash, base: base}), do: [base]
  defp expected_parents(%{mode: :merge, base: base, head: head}), do: [base, head]

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
