defmodule SymphonyElixir.GitHub.OperatorBatchProgress do
  @moduledoc """
  Advance an already-published batch toward its configured integration target.

  Only call this from the trusted operator. All observation callbacks must
  independently verify their source and bind the evidence to the candidate,
  not copy expected fields into unchecked results. Only this operator may
  write readiness and admission requests for its batch. A durable atomic
  claim must be synced before granting `:dispatch`, never released after an
  uncertain response. Later ticks reconcile observations and do not retry
  those writes. The merge itself is owned by OperatorRelease. An observed
  merge can reconcile an already-dispatched exact intent without asking
  admission, review, or policy for fresh authorization; this cannot write
  remotely. A moved target still holds unmerged work.
  """

  alias SymphonyElixir.GitHub.{BranchName, OperatorRelease}
  alias SymphonyElixir.ReleaseMergeJournal

  @type candidate :: %{
          repository: String.t(),
          target: String.t(),
          number: pos_integer(),
          base: String.t(),
          head: String.t(),
          tree: String.t()
        }

  @type result ::
          {:ok, :ready | {:merged, String.t()}}
          | {:hold, atom() | {:unattributed_failure, ReleaseMergeJournal.recovery_evidence()}}
          | {:error, atom()}
  @types_by_callback [read: 1, policy: 3, claim: 2, mark_ready: 1, request_admission: 1, admission: 1, review: 1]

  @doc """
  Run one lifecycle tick for an exact candidate. Adapters:

    * `read.(candidate)`: `{:ok, %{candidate: exact, state: :draft | :ready | :merged,
      current_base: sha}}` or an uncertain result. It must check the PR's
      identity, authoritative refs and tree; only a verified GitHub merge may
      use `:merged`. The current base may advance after that merge.
    * `policy.(action, candidate, evidence)`: `:allow` to proceed. The action
      is `:mark_ready`, `:request_admission`, or `:merge`.
    * `claim.(action, candidate)`: durable single-use `:dispatch` or `:claimed`
      after an earlier attempt; anything else holds. Used only for readiness
      and admission requests, not merging.
    * `mark_ready.(candidate)` and `request_admission.(candidate)`: single
      bounded writes, no retries; their return values are not evidence.
      `dispatch_ready.(candidate)` is an optional mark-ready action for adapters
      that delegate post-write verification to this tick's fresh readback.
    * `admission.(candidate)`: `:not_requested` to consider a first request,
      or `{:ok, %{candidate: exact, outcome: :passed, evidence: id}}` for
      verified success. A verified terminal failure with no safe attribution
      is `{:ok, %{candidate: exact, outcome: :unattributed_failure, run_id: id,
      attempt: n}}`. Pending or unknown failures are never attributed.
      Anything other than verified success holds.
    * `review.(candidate)`: `{:ok, %{candidate: exact, outcome: :approved,
      evidence: id}}` for independent verification, anything else holds.

  Check-running automation must separately gate expensive checks on admission,
  including PR creation and ready-for-review events.
  """
  @spec tick(term(), term(), GenServer.server(), term()) :: result()
  def tick(settings, candidate, merge_journal, adapters) do
    if valid?(settings, candidate, adapters) do
      advance(observe(adapters, candidate), settings, candidate, merge_journal, adapters)
    else
      {:error, :invalid_batch_progress_request}
    end
  catch
    _, _ -> {:hold, :observation_or_write_uncertain}
  end

  @doc """
  Prove the exact unmerged candidate is stale. Two matching fresh observations
  must agree on the moved target, and the exact merge slot must never have
  been dispatched. An ambiguous merge claim must reconcile before any rebuild.
  """
  @spec stale_base(term(), term(), GenServer.server(), term()) :: {:ok, String.t()} | :hold
  def stale_base(settings, candidate, journal, adapters) do
    with true <- valid?(settings, candidate, adapters),
         {:ok, base} <- moved_base(adapters, candidate),
         {:ok, ^base} <- moved_base(adapters, candidate),
         intent <- Map.put(candidate, :mode, Map.get(settings, :mode, :squash)),
         {:ok, :unclaimed} <- ReleaseMergeJournal.lookup(journal, intent) do
      {:ok, base}
    else
      _ -> :hold
    end
  catch
    _, _ -> :hold
  end

  defp moved_base(adapters, candidate) do
    case adapters.read.(candidate) do
      {:ok, %{candidate: ^candidate, state: phase, current_base: base}} when phase in [:draft, :ready] ->
        if sha?(base) and base != candidate.base, do: {:ok, base}, else: :hold

      _ ->
        :hold
    end
  end

  defp advance({:ok, :draft, observation}, _settings, candidate, _journal, adapters) do
    with :allow <- adapters.policy.(:mark_ready, candidate, observation),
         {:ok, :draft, _} <- observe(adapters, candidate),
         :dispatch <- adapters.claim.(:mark_ready, candidate) do
      dispatch_ready(adapters, candidate)

      case observe(adapters, candidate) do
        {:ok, :ready, _} -> {:ok, :ready}
        {:hold, :stale_candidate} = stale -> stale
        _ -> {:hold, :readiness_unconfirmed}
      end
    else
      {:hold, _} = hold -> hold
      {:ok, :ready, _} -> {:ok, :ready}
      _ -> {:hold, :readiness_not_authorized_or_claimed}
    end
  end

  defp advance({:ok, :merged, _}, settings, candidate, journal, _adapters),
    do: release_result(OperatorRelease.reconcile(settings, candidate, journal))

  defp advance({:ok, :ready, observation}, settings, candidate, journal, adapters) do
    case adapters.admission.(candidate) do
      :not_requested ->
        request_admission(adapters, candidate, observation)

      {:ok, %{candidate: ^candidate, outcome: :passed, evidence: id} = admission} when is_binary(id) and id != "" ->
        merge(settings, candidate, journal, adapters, observation, admission)

      {:ok, %{candidate: ^candidate, outcome: :unattributed_failure, run_id: run, attempt: attempt} = failure}
      when map_size(failure) == 4 and run in 1..9_007_199_254_740_991 and attempt in 1..2_147_483_647 ->
        {:hold, {:unattributed_failure, %{run_id: run, attempt: attempt}}}

      _ ->
        {:hold, :admission_unverified}
    end
  end

  defp advance({:hold, _} = hold, _settings, _candidate, _journal, _adapters), do: hold

  defp dispatch_ready(%{dispatch_ready: dispatch}, candidate) when is_function(dispatch, 1), do: dispatch.(candidate)
  defp dispatch_ready(adapters, candidate), do: adapters.mark_ready.(candidate)

  defp request_admission(adapters, candidate, observation) do
    with :allow <- adapters.policy.(:request_admission, candidate, observation),
         {:ok, :ready, _} <- observe(adapters, candidate),
         :dispatch <- adapters.claim.(:request_admission, candidate) do
      _result = adapters.request_admission.(candidate)
      {:hold, :admission_unverified}
    else
      {:hold, _} = hold -> hold
      _ -> {:hold, :admission_request_not_authorized_or_claimed}
    end
  end

  defp merge(settings, candidate, journal, adapters, observation, admission) do
    with {:ok, %{candidate: ^candidate, outcome: :approved, evidence: id} = review}
         when is_binary(id) and id != "" <- adapters.review.(candidate),
         :allow <- adapters.policy.(:merge, candidate, %{observation: observation, admission: admission, review: review}),
         {:ok, phase, _} when phase in [:ready, :merged] <- observe(adapters, candidate) do
      release(settings, candidate, journal, phase, %{candidate: candidate, admission: admission, review: review})
    else
      {:hold, _} = hold -> hold
      _ -> {:hold, :review_unverified_or_merge_not_authorized}
    end
  end

  defp release(settings, candidate, journal, :merged, _receipt),
    do: release_result(OperatorRelease.reconcile(settings, candidate, journal))

  defp release(settings, _candidate, journal, :ready, receipt),
    do: release_result(OperatorRelease.run(settings, receipt, journal))

  defp release_result({:ok, commit}), do: {:ok, {:merged, commit}}
  defp release_result({:error, reason}), do: {:hold, reason}

  defp observe(adapters, candidate) do
    case adapters.read.(candidate) do
      {:ok, %{candidate: ^candidate, state: :merged} = observation} ->
        {:ok, :merged, observation}

      {:ok, %{candidate: ^candidate, state: phase, current_base: current} = observation}
      when phase in [:draft, :ready] ->
        if current == candidate.base, do: {:ok, phase, observation}, else: {:hold, :stale_candidate}

      _ ->
        {:hold, :candidate_unverified}
    end
  end

  defp valid?(settings, candidate, adapters) when is_map(adapters) do
    valid_candidate?(candidate) and release_settings?(settings, candidate) and
      Enum.all?(@types_by_callback, fn {key, arity} -> is_function(Map.get(adapters, key), arity) end)
  end

  defp valid?(_, _, _), do: false

  defp valid_candidate?(%{repository: repo, target: target, number: number, base: base, head: head, tree: tree} = candidate)
       when map_size(candidate) == 6 and is_binary(repo) and is_integer(number) and number > 0 and base != head do
    Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo) and
      BranchName.valid?(target) and Enum.all?([base, head, tree], &sha?/1)
  end

  defp valid_candidate?(_), do: false

  defp release_settings?(
         %{repository: repo, target: target, required_check: check, gh_path: path} = settings,
         %{repository: repo, target: target}
       )
       when is_binary(check) and byte_size(check) > 0 and is_binary(path) do
    Path.type(path) == :absolute and not String.contains?(path, <<0>>) and String.trim(check) != "" and
      Map.get(settings, :mode, :squash) in [:merge, :squash] and runner_settings?(settings)
  end

  defp release_settings?(_, _), do: false

  defp runner_settings?(settings) do
    timeout = Map.get(settings, :timeout_ms, 5_000)
    runner = Map.get(settings, :runner)
    is_integer(timeout) and timeout in 1..30_000 and (is_nil(runner) or is_function(runner, 3))
  end

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
