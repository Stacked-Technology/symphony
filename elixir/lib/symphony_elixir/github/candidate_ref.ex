defmodule SymphonyElixir.GitHub.CandidateRef do
  @moduledoc """
  Prepare one exact immutable candidate ref through trusted operator adapters.

  The adapters authenticate repo/ref reads, verify the local Git object, and
  render only the configured create-only namespace writable. The create
  callback must enforce server-side immutability, with no update or delete
  permission usable on published candidate refs. It may only create the
  exact supplied ref at its head, never push or retarget an integration
  branch. The host owns the durable single-attempt claim.

  Reading the target before and after creation does not lock it. Every later
  admission and PR action must separately verify the exact current base.
  """

  alias SymphonyElixir.GitHub.BranchName

  @type scope :: %{repository: String.t(), target: String.t(), namespace: String.t()}
  @type candidate :: %{base: String.t(), head: String.t(), tree: String.t()}
  @type intent :: %{
          repository: String.t(),
          target: String.t(),
          base: String.t(),
          head: String.t(),
          tree: String.t(),
          ref: String.t()
        }
  @type adapters :: %{
          base: (String.t(), String.t() -> {:ok, String.t()} | :unknown),
          commit: (String.t(), String.t() -> {:ok, %{head: String.t(), tree: String.t()}} | :unknown),
          read_ref: (String.t(), String.t() -> :missing | :unknown | {:ok, %{head: String.t(), immutable: boolean()}}),
          claim: (intent() -> :claimed | :already_claimed | :unknown),
          create_ref: (intent() -> :accepted | :rejected | :unknown)
        }

  @doc """
  Observe or create `refs/heads/<namespace>/<head>` and verify actual state.

  A confirmed existing ref must have the exact head and trusted immutable
  protection. A recorded claim with no confirmed ref is not retried.
  """
  @spec prepare(scope(), candidate(), adapters()) :: {:ok, intent()} | {:error, atom()}
  def prepare(%{repository: repo, target: target, namespace: ns}, %{base: base, head: head, tree: tree}, adapters)
      when is_map(adapters) do
    if repository?(repo) and valid_refs?(target, ns) and Enum.all?([base, head, tree], &oid?/1) and base != head and
         adapters?(adapters) do
      intent = %{repository: repo, target: target, base: base, head: head, tree: tree, ref: "refs/heads/#{ns}/#{head}"}
      stage(intent, adapters)
    else
      {:error, :invalid_candidate_ref_request}
    end
  end

  def prepare(_, _, _), do: {:error, :invalid_candidate_ref_request}

  defp stage(%{repository: repo, head: head, tree: tree} = intent, adapters) do
    with :ok <- current?(intent, adapters),
         {:ok, %{head: ^head, tree: ^tree}} <- adapters.commit.(repo, head) do
      observe_or_create(intent, adapters)
    else
      {:error, _} = error -> error
      _ -> {:error, :commit_unverified}
    end
  end

  defp observe_or_create(intent, adapters) do
    case observe_ref(intent, adapters) do
      :present -> finish(intent, adapters)
      :missing -> claim(intent, adapters)
      {:error, _} = error -> error
    end
  end

  defp claim(intent, adapters) do
    case adapters.claim.(intent) do
      :claimed -> create(intent, adapters)
      :already_claimed -> confirm(intent, adapters)
      _ -> {:error, :claim_unconfirmed}
    end
  end

  defp create(intent, adapters) do
    with :ok <- current?(intent, adapters),
         :missing <- observe_ref(intent, adapters) do
      _attempt = adapters.create_ref.(intent)
      confirm(intent, adapters)
    else
      :present -> finish(intent, adapters)
      {:error, _} = error -> error
    end
  end

  defp confirm(intent, adapters) do
    case observe_ref(intent, adapters) do
      :present -> finish(intent, adapters)
      :missing -> {:error, :creation_unconfirmed}
      {:error, _} = error -> error
    end
  end

  defp finish(intent, adapters) do
    with :ok <- current?(intent, adapters), do: {:ok, intent}
  end

  defp observe_ref(%{repository: repo, ref: ref, head: head}, adapters) do
    case adapters.read_ref.(repo, ref) do
      {:ok, %{head: ^head, immutable: true}} -> :present
      {:ok, %{head: ^head}} -> {:error, :ref_not_immutable}
      {:ok, %{head: _}} -> {:error, :ref_collision}
      :missing -> :missing
      _ -> {:error, :ref_status_unknown}
    end
  end

  defp current?(%{repository: repo, target: target, base: base}, adapters) do
    case adapters.base.(repo, target) do
      {:ok, ^base} -> :ok
      {:ok, _} -> {:error, :stale_base}
      _ -> {:error, :base_unverified}
    end
  end

  defp valid_refs?(target, ns) do
    BranchName.valid?(target) and BranchName.valid?(ns) and target != ns and
      not String.starts_with?(target, ns <> "/") and not String.starts_with?(ns, target <> "/")
  end

  defp repository?(repo) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)
  end

  defp adapters?(adapter) do
    [base: 2, commit: 2, read_ref: 2, claim: 1, create_ref: 1]
    |> Enum.all?(fn {key, arity} -> is_function(Map.get(adapter, key), arity) end)
  end

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
