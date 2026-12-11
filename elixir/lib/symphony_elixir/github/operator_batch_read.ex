defmodule SymphonyElixir.GitHub.OperatorBatchRead do
  @moduledoc """
  Read authoritative GitHub state for one published operator batch.

  This is not admission, review or merge authorization. The operator release
  journal must independently reconcile a merged observation. The adapter
  never marks ready, dispatches, chooses a PR, or writes. Proof links are built
  from verified identifiers, not remote-provided URLs.
  """

  alias SymphonyElixir.ChangesetStore
  alias SymphonyElixir.GitHub.{BranchName, OperatorCli}

  @type observation :: %{
          required(:candidate) => map(),
          required(:state) => :draft | :ready | :merged,
          required(:current_base) => String.t(),
          required(:links) => %{optional(atom()) => String.t()},
          optional(:merge_commit) => String.t()
        }

  @doc """
  Read using the signed-in operator CLI, pinned to GitHub.com and read-only.

  Settings require `:repository`, `:target`, `:candidate_namespace`,
  `:actor_id` and an absolute `:gh_path`. Optional `:mode` (default squash),
  `:timeout_ms` and trusted `:runner` follow OperatorCli.
  With a trusted `:changeset_inventory` store or operator `:checkout`, an open PR uses the
  hash-verified local head tree. Merged observations use GitHub for both commits.
  """
  @spec read(term(), term()) :: {:ok, observation()} | :unknown
  def read(settings, candidate) do
    with {:ok, scope} <- scope(settings, candidate),
         {:ok, cli} <- GenServer.start(OperatorCli, cli_options(settings, candidate, scope.mode)) do
      try do
        observe(scope, candidate, OperatorCli.transport(cli))
      after
        GenServer.stop(cli)
      end
    else
      _ -> :unknown
    end
  catch
    :exit, _ -> :unknown
  end

  @doc "Read using an authenticated bounded trusted GET-only callback."
  @spec read(term(), term(), term()) :: {:ok, observation()} | :unknown
  def read(settings, candidate, request) when is_function(request, 3) do
    case scope(settings, candidate) do
      {:ok, scope} -> observe(scope, candidate, request)
      _ -> :unknown
    end
  end

  def read(_, _, _), do: :unknown

  defp observe(scope, %{tree: tree} = candidate, request) do
    with {:ok, observation} <- pull(scope, candidate, request),
         {:ok, ^tree} <- head_tree(scope, candidate, observation, request),
         {:ok, current} <- target(scope, candidate.target, request) do
      classify(scope, candidate, observation, current, request)
    else
      _ -> :unknown
    end
  catch
    _, _ -> :unknown
  end

  defp pull(scope, %{repository: repo, target: target, head: head, number: number}, request) do
    %{actor: actor, branch: branch, api: api} = scope

    case request.(:get, "#{api}/pulls/#{number}", nil) do
      {:ok,
       %{
         "number" => ^number,
         "user" => %{"id" => ^actor},
         "base" => %{"ref" => ^target, "sha" => base, "repo" => %{"full_name" => ^repo}},
         "head" => %{"ref" => ^branch, "sha" => ^head, "repo" => %{"full_name" => ^repo}}
       } = pull} ->
        if sha?(base), do: {:ok, pull}, else: :unknown

      _ ->
        :unknown
    end
  end

  defp classify(scope, candidate, %{"state" => "closed", "merged" => true, "draft" => false} = pull, current, request) do
    merged = pull["merge_commit_sha"]
    expected = if scope.mode == :merge, do: [candidate.base, candidate.head], else: [candidate.base]

    with true <- sha?(merged) and merged != candidate.head and merged != candidate.base,
         {:ok, %{"sha" => ^merged, "tree" => %{"sha" => tree}, "parents" => parents}} when is_list(parents) <-
           commit(scope, request, merged),
         true <- tree == candidate.tree,
         true <- Enum.map(parents, &parent_sha/1) == expected do
      {:ok,
       scope
       |> result(candidate, :merged, current)
       |> Map.put(:merge_commit, merged)
       |> put_in([:links, :merge_commit], "#{scope.web}/commit/#{merged}")}
    else
      _ -> :unknown
    end
  end

  defp classify(scope, candidate, %{"state" => "open", "merged" => false, "draft" => draft, "base" => %{"sha" => base}}, current, _)
       when is_boolean(draft) do
    if base in [current, candidate.base] do
      {:ok, result(scope, candidate, if(draft, do: :draft, else: :ready), current)}
    else
      :unknown
    end
  end

  defp classify(_, _, _, _, _), do: :unknown

  defp parent_sha(%{"sha" => sha}), do: sha
  defp parent_sha(_), do: nil
  defp commit(scope, request, sha), do: request.(:get, "#{scope.api}/git/commits/#{sha}", nil)

  defp head_tree(scope, %{head: head} = candidate, observation, request) do
    case local_head_tree(scope, candidate, observation) do
      {:ok, _} = verified ->
        verified

      :unknown ->
        case commit(scope, request, head) do
          {:ok, %{"sha" => ^head, "tree" => %{"sha" => tree}}} -> {:ok, tree}
          _ -> :unknown
        end
    end
  end

  defp local_head_tree(%{store: store}, %{repository: repo, head: head}, %{"state" => "open", "merged" => false}),
    do: ChangesetStore.verified_commit_tree(store, repo, head)

  defp local_head_tree(_, _, _), do: :unknown

  defp target(scope, target, request) do
    with {:ok, %{"name" => ^target, "commit" => %{"sha" => sha}}} <-
           request.(:get, "#{scope.api}/branches/#{URI.encode(target, &URI.char_unreserved?/1)}", nil),
         true <- sha?(sha) do
      {:ok, sha}
    else
      _ -> :unknown
    end
  end

  defp result(scope, candidate, phase, current) do
    %{
      candidate: candidate,
      state: phase,
      current_base: current,
      links: %{
        pull_request: "#{scope.web}/pull/#{candidate.number}",
        candidate_commit: "#{scope.web}/commit/#{candidate.head}",
        observed_target_commit: "#{scope.web}/commit/#{current}"
      }
    }
  end

  defp scope(
         %{repository: repo, target: target, candidate_namespace: namespace, actor_id: actor} = settings,
         %{repository: repo, target: target, head: head, base: base, tree: tree, number: number} = candidate
       )
       when map_size(candidate) == 6 and is_integer(actor) and actor > 0 and is_integer(number) and number > 0 do
    mode = Map.get(settings, :mode, :squash)

    if repo?(repo) and valid_branch_scope?(namespace, target) and valid_revision?(mode, base, head, tree) do
      {:ok, %{branch: "#{namespace}/#{head}", actor: actor, mode: mode, api: "/repos/#{repo}", web: "https://github.com/#{repo}", store: local_store(settings)}}
    else
      :unknown
    end
  end

  defp scope(_, _), do: :unknown

  defp local_store(%{changeset_inventory: store}), do: store

  defp local_store(%{checkout: path, repository: repository}) when is_binary(path) do
    case ChangesetStore.open(path, repository) do
      {:ok, store} -> store
      _ -> nil
    end
  end

  defp local_store(_), do: nil

  defp valid_revision?(mode, base, head, tree) do
    base != head and mode in [:merge, :squash] and Enum.all?([base, head, tree], &sha?/1)
  end

  defp cli_options(settings, candidate, mode) do
    cli = Map.take(settings, [:gh_path, :timeout_ms, :runner])
    scope = Map.take(candidate, [:repository, :target, :number, :head, :base])
    Map.to_list(Map.merge(cli, Map.put(scope, :mode, mode)))
  end

  defp repo?(repo), do: is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)

  defp valid_branch_scope?(namespace, target) do
    BranchName.valid?(namespace) and BranchName.valid?(target) and namespace != target and
      not String.starts_with?(target, namespace <> "/") and not String.starts_with?(namespace, target <> "/")
  end

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
