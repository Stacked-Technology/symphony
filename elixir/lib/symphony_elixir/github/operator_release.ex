defmodule SymphonyElixir.GitHub.OperatorRelease do
  @moduledoc """
  One checked merge for the trusted, single Mac delivery owner.

  The caller verifies admission and review using trusted evidence before
  supplying two attestations of the exact same PR/base/head/tree. This
  module does not inspect worker claims or grant review. It prepares a
  read-only CLI transport; only CheckedMerge's final validated PUT may
  claim a durable attempt and construct a writable transport. Any later
  invocation of a claimed intent can only reconcile.

  GitHub's head-pinned merge API does not pin the target SHA. Use strict
  protection and repository-owner controls, and never report a merge as
  confirmed unless its actual parents and tree match the validated intent.
  """

  alias SymphonyElixir.GitHub.{CheckedMerge, OperatorCli}
  alias SymphonyElixir.ReleaseMergeJournal

  @type result :: {:ok, String.t()} | {:error, atom()}

  @doc """
  Merge or reconcile a receipt in the configured repository and target.
  Required settings are `:repository`, `:target`, `:required_check`, and
  `:gh_path`; `:mode` is `:merge` or defaults to `:squash`. Optional CLI
  settings are `:timeout_ms` and the trusted `:runner`.

  The receipt is `%{candidate: candidate, admission: admission, review: review}`.
  Each attestation includes that exact `:candidate` and a nonempty `:evidence`
  reference, plus `outcome: :passed` for admission or `outcome: :approved`
  for review. The verified candidate has repository, target, number, base,
  head and tree; the journal also binds the selected merge mode.
  """
  @spec run(term(), term(), GenServer.server()) :: result()
  def run(%{repository: repo, target: target, required_check: check, gh_path: path} = config, receipt, journal)
      when is_binary(check) and check != "" and is_binary(path) do
    with {:ok, %{repository: ^repo, target: ^target} = candidate} <- candidate(receipt),
         mode when mode in [:merge, :squash] <- Map.get(config, :mode, :squash),
         intent = Map.put(candidate, :mode, mode),
         {:ok, journal_state} <- ReleaseMergeJournal.lookup(journal, intent) do
      perform(config, journal, intent, journal_state)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_operator_release_receipt}
    end
  catch
    :exit, _ -> {:error, :merge_journal_unavailable}
  end

  def run(_config, _receipt, _journal), do: {:error, :invalid_operator_release_settings}

  @doc """
  Reconcile an already-dispatched merge without obtaining new approval or
  dispatching again. An exact existing journal claim and fresh authenticated
  PR/commit observations are both required; a recorded confirmation by itself
  is not evidence that the requested remote merge still matches.
  """
  @spec reconcile(term(), term(), GenServer.server()) :: result()
  def reconcile(%{repository: repo, target: target, gh_path: path} = config, candidate, journal)
      when is_binary(path) do
    with %{repository: ^repo, target: ^target, number: _, base: _, head: _, tree: _}
         when map_size(candidate) == 6 <- candidate,
         mode when mode in [:merge, :squash] <- Map.get(config, :mode, :squash),
         intent <- Map.put(candidate, :mode, mode),
         {:ok, recorded} <- ReleaseMergeJournal.lookup(journal, intent),
         {:ok, expected_commit} <- previous_dispatch(recorded) do
      with_cli(cli_options(config, intent), &confirm_readback(&1, journal, intent, expected_commit))
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_operator_release_receipt}
    end
  catch
    :exit, _ -> {:error, :merge_journal_unavailable}
  end

  def reconcile(_, _, _), do: {:error, :invalid_operator_release_settings}

  defp previous_dispatch(:unclaimed), do: {:error, :merge_attempt_not_found}
  defp previous_dispatch(:uncertain), do: {:ok, :observed}
  defp previous_dispatch({:confirmed, commit}), do: {:ok, commit}

  defp candidate(%{candidate: candidate, admission: admission, review: review}) do
    with %{repository: _, target: _, number: _, base: _, head: _, tree: _} when map_size(candidate) == 6 <- candidate,
         %{candidate: ^candidate, outcome: :passed, evidence: admission_evidence} <- admission,
         %{candidate: ^candidate, outcome: :approved, evidence: review_evidence} <- review,
         true <- evidence?(admission_evidence) and evidence?(review_evidence) do
      {:ok, candidate}
    else
      _ -> {:error, :invalid_operator_release_receipt}
    end
  end

  defp candidate(_receipt), do: {:error, :invalid_operator_release_receipt}

  defp perform(config, journal, intent, journal_state) do
    opts = cli_options(config, intent)

    with_cli(opts, fn read ->
      request = request_policy(read, journal, intent, journal_state, opts)
      accepted = Map.merge(intent, %{outcome: :passed, reviewed: true})

      with {:ok, commit} <- CheckedMerge.run(config, accepted, request),
           do: confirm_readback(read, journal, intent, commit)
    end)
  end

  defp request_policy(read, journal, intent, :unclaimed, opts) do
    fn
      :put, endpoint, body ->
        case ReleaseMergeJournal.claim(journal, intent) do
          {:ok, :dispatch} -> with_cli([{:allow_merge, true} | opts], & &1.(:put, endpoint, body))
          _ -> {:error, :write_not_authorized}
        end

      method, endpoint, body ->
        read.(method, endpoint, body)
    end
  end

  defp request_policy(read, _journal, _intent, _already_claimed, _opts), do: read

  defp confirm_readback(read, journal, intent, expected_commit) do
    with {:ok, proof} <- confirmed_evidence(read, intent, expected_commit) do
      ReleaseMergeJournal.confirm(journal, intent, proof)
    end
  end

  defp confirmed_evidence(read, %{repository: repo, target: target, number: number, head: head} = intent, expected_commit) do
    prefix = "/repos/#{repo}"
    pr_path = "#{prefix}/pulls/#{number}"

    with {:ok, %{"merge_commit_sha" => commit} = pull} when is_binary(commit) <- read.(:get, pr_path, nil),
         true <- expected_commit == :observed or expected_commit == commit,
         true <- merged_pull?(pull, intent, commit),
         {:ok, %{"sha" => ^commit, "tree" => %{"sha" => tree}, "parents" => parents}} <-
           read.(:get, "#{prefix}/git/commits/#{commit}", nil),
         true <- is_list(parents) and Enum.all?(parents, &match?(%{"sha" => sha} when is_binary(sha), &1)) do
      {:ok, %{repository: repo, target: target, number: number, head: head, merge_commit: commit, tree: tree, parents: Enum.map(parents, & &1["sha"]), merged: true}}
    else
      _ -> {:error, :merge_unconfirmed}
    end
  end

  defp merged_pull?(pull, %{repository: repo, target: target, number: number, head: head}, commit) do
    match?(
      %{
        "number" => ^number,
        "state" => "closed",
        "merged" => true,
        "merge_commit_sha" => ^commit,
        "base" => %{"ref" => ^target, "repo" => %{"full_name" => ^repo}},
        "head" => %{"sha" => ^head, "repo" => %{"full_name" => ^repo}}
      },
      pull
    )
  end

  defp cli_options(config, intent) do
    intent
    |> Map.take([:repository, :target, :number, :head, :base, :mode])
    |> Map.merge(Map.take(config, [:gh_path, :timeout_ms, :runner]))
    |> Map.to_list()
  end

  defp with_cli(options, callback) do
    case OperatorCli.start_link(options) do
      {:ok, pid} ->
        try do
          callback.(OperatorCli.transport(pid))
        after
          GenServer.stop(pid)
        end

      _ ->
        {:error, :operator_cli_unavailable}
    end
  end

  defp evidence?(value), do: is_binary(value) and byte_size(value) in 1..512 and String.valid?(value) and String.trim(value) != ""
end
