defmodule SymphonyElixir.OperatorProgressAdapters do
  @moduledoc """
  Trusted operator callbacks for advancing an already published PR.

  Readiness uses current GitHub evidence and scoped signed-in gh. The
  operator-owned launcher implements policy, durable single-use claims,
  admission, and independent review. A command response cannot authorize
  another candidate: all responses must echo its exact six-field scope,
  and action-bearing responses must echo the action. No raw GitHub response,
  credentials, or paths from a worker are forwarded to the launcher.

  The launcher is responsible for durable claims and trusted attestations.
  Deploy only with an independently protected launcher and with repository
  automation holding expensive checks until admission, even when a draft is
  marked ready.
  """

  alias SymphonyElixir.GitHub.{BranchName, OperatorBatchRead, OperatorMarkReady, OperatorReadyCli}
  alias SymphonyElixir.TrustedAdapterCommand

  @operations ~w(progress_policy progress_claim progress_request_admission progress_admission progress_review)
  @phases %{draft: "draft", ready: "ready", merged: "merged"}
  @actions %{mark_ready: "mark_ready", request_admission: "request_admission", merge: "merge"}
  @type command :: (map(), String.t(), map() -> TrustedAdapterCommand.result())
  @type adapter_map :: %{required(atom()) => function()}

  @doc """
  Build one operator's callbacks from exact GitHub settings and the guarded
  local command plan. Optional command runner is for trusted dependency
  injection. Set standard OperatorBatchRead GitHub settings.
  """
  @spec build(term(), term()) :: {:ok, adapter_map()} | {:error, :invalid_progress_adapter_settings}
  def build(settings, plan), do: build(settings, plan, &TrustedAdapterCommand.run/3)

  @spec build(term(), term(), command()) :: {:ok, adapter_map()} | {:error, :invalid_progress_adapter_settings}

  def build(settings, %{operations: ops} = plan, command) when is_list(ops) and is_function(command, 3) do
    if settings?(settings) and Enum.all?(@operations, &(&1 in ops)) do
      {:ok, adapters(settings, plan, command)}
    else
      {:error, :invalid_progress_adapter_settings}
    end
  end

  def build(_, _, _), do: {:error, :invalid_progress_adapter_settings}

  defp adapters(settings, plan, command) do
    get = fn candidate -> OperatorBatchRead.read(settings, candidate) end

    execute = fn operation, candidate, extra ->
      scoped_command(settings, plan, command, operation, candidate, extra)
    end

    %{
      read: get,
      mark_ready: fn candidate -> mark_ready(settings, candidate, get, &OperatorMarkReady.run/3) end,
      dispatch_ready: fn candidate -> mark_ready(settings, candidate, get, &OperatorMarkReady.dispatch/3) end,
      policy: fn action, candidate, evidence -> policy(execute, action, candidate, evidence) end,
      claim: fn action, candidate -> claim(execute, action, candidate) end,
      request_admission: fn candidate -> request_admission(execute, candidate) end,
      admission: fn candidate -> attestation(execute, candidate, :admission) end,
      review: fn candidate -> attestation(execute, candidate, :review) end
    }
  end

  defp mark_ready(settings, candidate, read, dispatch) do
    if candidate?(settings, candidate) do
      options =
        settings
        |> Map.take([:repository, :target, :candidate_namespace, :actor_id, :gh_path, :timeout_ms, :runner])
        |> Map.merge(Map.take(candidate, [:number, :base, :head, :tree]))
        |> Map.put(:allow_mark_ready, true)
        |> Map.to_list()

      # Called only after the progress tick has obtained a durable claim.
      # A failed CLI startup cannot exit the long-lived delivery coordinator.
      case GenServer.start(OperatorReadyCli, options) do
        {:ok, client} ->
          try do
            dispatch.(settings, candidate, %{read: read, graphql: OperatorReadyCli.transport(client)})
          after
            GenServer.stop(client)
          end

        _ ->
          {:error, :unknown}
      end
    else
      {:error, :unknown}
    end
  catch
    :exit, _ -> {:error, :unknown}
  end

  defp policy(execute, action, candidate, evidence) do
    with {:ok, action_name} <- Map.fetch(@actions, action),
         {:ok, proof} <- proof(action, candidate, evidence),
         {:ok, %{"action" => ^action_name, "status" => "allow"} = response} <-
           execute.("progress_policy", candidate, %{"action" => action_name, "proof" => proof}),
         true <- map_size(response) == 3 do
      :allow
    else
      _ -> :hold
    end
  end

  defp claim(execute, action, candidate) when action in [:mark_ready, :request_admission] do
    action_name = Map.fetch!(@actions, action)

    case execute.("progress_claim", candidate, %{"action" => action_name}) do
      {:ok, %{"action" => ^action_name, "status" => "dispatch"} = response} when map_size(response) == 3 -> :dispatch
      {:ok, %{"action" => ^action_name, "status" => "claimed"} = response} when map_size(response) == 3 -> :claimed
      _ -> :unknown
    end
  end

  defp claim(_, _, _), do: :unknown

  defp request_admission(execute, candidate) do
    case execute.("progress_request_admission", candidate, %{}) do
      {:ok, %{"status" => "accepted"} = response} when map_size(response) == 2 -> :accepted
      _ -> :unknown
    end
  end

  defp attestation(execute, candidate, :admission) do
    case execute.("progress_admission", candidate, %{}) do
      {:ok, %{"status" => "not_requested"} = response} when map_size(response) == 2 ->
        :not_requested

      {:ok, %{"status" => "pending"} = response} when map_size(response) == 2 ->
        :pending

      {:ok, %{"status" => "passed", "evidence" => id} = response} when map_size(response) == 3 ->
        trusted_attestation(candidate, :passed, id)

      {:ok, %{"status" => "failed", "kind" => "unattributed", "run_id" => run, "attempt" => attempt} = response}
      when map_size(response) == 5 and run in 1..9_007_199_254_740_991 and attempt in 1..2_147_483_647 ->
        {:ok, %{candidate: candidate, outcome: :unattributed_failure, run_id: run, attempt: attempt}}

      _ ->
        :unknown
    end
  end

  defp attestation(execute, candidate, :review) do
    case execute.("progress_review", candidate, %{}) do
      {:ok, %{"status" => "pending"} = response} when map_size(response) == 2 ->
        :pending

      {:ok, %{"status" => "approved", "evidence" => id} = response} when map_size(response) == 3 ->
        trusted_attestation(candidate, :approved, id)

      _ ->
        :unknown
    end
  end

  defp trusted_attestation(candidate, outcome, id) do
    if evidence_id?(id), do: {:ok, %{candidate: candidate, outcome: outcome, evidence: id}}, else: :unknown
  end

  defp proof(:merge, candidate, %{
         observation: observation,
         admission: %{candidate: candidate, outcome: :passed, evidence: admission},
         review: %{candidate: candidate, outcome: :approved, evidence: review}
       }) do
    with {:ok, proof} <- observation(candidate, observation, [:ready, :merged]),
         true <- evidence_id?(admission) and evidence_id?(review) do
      {:ok, Map.merge(proof, %{"admission_evidence" => admission, "review_evidence" => review})}
    else
      _ -> :unknown
    end
  end

  defp proof(:mark_ready, candidate, observation), do: observation(candidate, observation, [:draft])
  defp proof(:request_admission, candidate, observation), do: observation(candidate, observation, [:ready])
  defp proof(_, _, _), do: :unknown

  defp observation(candidate, %{candidate: candidate, state: phase, current_base: base}, phases) do
    if phase in phases and sha?(base) and (phase == :merged or base == candidate.base) do
      {:ok, %{"phase" => Map.fetch!(@phases, phase), "current_base" => base}}
    else
      :unknown
    end
  end

  defp observation(_, _, _), do: :unknown

  defp scoped_command(settings, plan, command, operation, candidate, extra) do
    if candidate?(settings, candidate) do
      exact = Map.new(candidate, fn {key, value} -> {Atom.to_string(key), value} end)
      payload = Map.put(extra, "candidate", exact)

      case command.(plan, operation, payload) do
        {:ok, %{"candidate" => ^exact}} = response -> response
        _ -> :unknown
      end
    else
      :unknown
    end
  catch
    _, _ -> :unknown
  end

  defp candidate?(
         %{repository: repo, target: target},
         %{repository: repo, target: target, number: number, head: head, tree: tree, base: base} = candidate
       )
       when map_size(candidate) == 6 and is_integer(number) and number in 1..2_147_483_647 and base != head do
    Enum.all?([head, tree, base], &sha?/1)
  end

  defp candidate?(_, _), do: false

  defp settings?(%{repository: repo, target: target, candidate_namespace: ns, actor_id: actor, gh_path: path} = settings) do
    repo?(repo) and branch_scope?(target, ns) and is_integer(actor) and actor > 0 and cli_settings?(path, settings)
  end

  defp settings?(_), do: false

  defp cli_settings?(path, settings) do
    timeout = Map.get(settings, :timeout_ms, 5_000)
    runner = Map.get(settings, :runner)

    is_binary(path) and String.starts_with?(path, "/") and not String.contains?(path, <<0>>) and
      is_integer(timeout) and timeout in 1..30_000 and (is_nil(runner) or is_function(runner, 3))
  end

  defp branch_scope?(target, ns) do
    BranchName.valid?(target) and BranchName.valid?(ns) and target != ns and
      not String.starts_with?(target, ns <> "/") and not String.starts_with?(ns, target <> "/")
  end

  defp repo?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)
  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
  defp evidence_id?(value), do: is_binary(value) and byte_size(value) in 1..2048 and String.trim(value) != ""
end
