defmodule SymphonyElixir.OperatorStaleRecovery do
  @moduledoc """
  Locally rebuild a verified stale published batch before requesting durable
  retirement and requeue. The launcher supplies the ordered original tasks
  and atomically records disposition; it does not decide whether Git rebased
  successfully or perform a remote mutation. The exact stale proof is
  checked again after Git runs. Replacement commits must subsequently pass
  the normal inventory, integration, validation and admission pipeline.

  A rebase does not change any remote ref or mark a task done. All original
  task IDs are partitioned into replacements and exact failure/uncertainty
  routes, recorded together when retiring the old batch. Previously attempted
  or uncertain merges do not qualify as stale.
  """

  alias SymphonyElixir.BatchCandidate

  @type result :: :requeued | :hold
  @type request :: (String.t(), map() -> term())

  @doc "Rebuild through the trusted local checkout, then request an exact CAS."
  @spec recover(map(), map(), map(), (-> {:ok, String.t()} | :hold), request()) :: result()
  def recover(settings, scope, candidate, prove_stale, request),
    do: recover(settings, scope, candidate, prove_stale, request, &BatchCandidate.rebase/4)

  @doc false
  @spec recover(map(), map(), map(), (-> {:ok, String.t()} | :hold), request(), function()) :: result()
  def recover(settings, scope, candidate, prove_stale, request, rebase) do
    with {:ok, new_base} <- prove_stale.(),
         params <- %{"scope" => scope, "candidate" => candidate, "new_base" => new_base},
         {:ok, %{"changesets" => changesets} = reply} <- request.("progress_rebase_plan", params),
         true <- reply == Map.merge(params, %{"status" => "planned", "changesets" => changesets}),
         true <- valid_changesets?(changesets) do
      original = original(candidate, changesets)
      prepared = rebase.(settings.checkout, original, new_base, settings.identity)
      finish(prepared, changesets, params, prove_stale, request)
    else
      _ -> :hold
    end
  catch
    _, _ -> :hold
  end

  defp finish({:ok, result}, changesets, %{"new_base" => new_base} = params, prove_stale, request) when is_map(result) do
    by_sha = Map.new(changesets, &{&1["commit"], &1})

    with {:ok, replacements} <- replacements(changesets, result[:rebased]),
         {:ok, issues} <- issue_routes(by_sha, result),
         true <- complete?(by_sha, replacements, issues),
         {:ok, exact} <- rebuilt_candidate(result[:candidate], new_base, replacements),
         {:ok, ^new_base} <- prove_stale.() do
      payload = Map.merge(params, %{"changesets" => changesets, "rebuilt" => exact, "replacements" => replacements, "issues" => issues})
      if request.("progress_requeue", payload) == acknowledged(payload, "requeued"), do: :requeued, else: :hold
    else
      _ -> :hold
    end
  end

  defp finish(_, _, _, _, _), do: :hold

  defp issue_routes(by_sha, result) do
    groups = [
      {:conflicts, "conflict"},
      {:already_integrated, "already_integrated"},
      {:unchanged, "unchanged"},
      {:blocked, "blocked"},
      {:interactions, "interaction"}
    ]

    Enum.reduce_while(groups, {:ok, []}, fn {key, kind}, {:ok, acc} ->
      case issue_group(by_sha, kind, Map.get(result, key)) do
        {:ok, issues} -> {:cont, {:ok, acc ++ issues}}
        _ -> {:halt, :hold}
      end
    end)
  end

  defp issue_group(by_sha, kind, entries) when is_list(entries) and length(entries) <= 32 do
    issues = Enum.map(entries, &issue(by_sha, kind, &1))
    if Enum.all?(issues, &is_map/1), do: {:ok, issues}, else: :hold
  end

  defp issue_group(_, _, _), do: :hold

  defp issue(by_sha, "blocked" = kind, %{original: sha, prerequisites: [_ | _] = related}),
    do: issue_link(by_sha, kind, sha, related)

  defp issue(by_sha, "interaction" = kind, %{original: sha, with: [_ | _] = related}),
    do: issue_link(by_sha, kind, sha, related)

  defp issue(by_sha, kind, sha) when kind in ["conflict", "already_integrated", "unchanged"] and is_binary(sha),
    do: issue_link(by_sha, kind, sha, [])

  defp issue(_, _, _), do: nil

  defp issue_link(by_sha, kind, sha, related) when is_list(related) and length(related) <= 32 do
    task = by_sha[sha]
    links = Enum.map(related, &by_sha[&1])

    if is_map(task) and sha not in related and Enum.all?(links, &is_map/1) and Enum.uniq(links) == links,
      do: Map.merge(task, %{"kind" => kind, "related" => links}),
      else: nil
  end

  defp issue_link(_, _, _, _), do: nil

  defp complete?(by_sha, replacements, issues) do
    ids = Enum.map(replacements, & &1["original"]) ++ Enum.map(issues, & &1["commit"])
    Enum.sort(ids) == Enum.sort(Map.keys(by_sha))
  end

  defp replacements(changesets, mappings) when is_list(mappings) and length(mappings) <= length(changesets) do
    by_sha = Map.new(changesets, &{&1["commit"], &1})
    entries = Enum.map(mappings, &replacement(by_sha, &1))

    if Enum.all?(entries, &is_map/1) and Enum.uniq_by(entries, & &1["rebased"]) == entries,
      do: {:ok, entries},
      else: :hold
  end

  defp replacements(_, _), do: :hold

  defp replacement(by_sha, %{original: sha, commit: rebased}) do
    if is_map(by_sha[sha]) and sha?(rebased) and rebased != sha,
      do: %{"id" => by_sha[sha]["id"], "original" => sha, "rebased" => rebased}
  end

  defp replacement(_, _), do: nil

  defp rebuilt_candidate(nil, _base, []), do: {:ok, nil}

  defp rebuilt_candidate(%{base: base, head: head, tree: tree, changesets: commits}, base, [_ | _] = replacements) do
    if sha?(head) and sha?(tree) and head != base and commits == Enum.map(replacements, & &1["rebased"]),
      do: {:ok, %{"base" => base, "head" => head, "tree" => tree, "changesets" => commits}},
      else: :hold
  end

  defp rebuilt_candidate(_, _, _), do: :hold

  defp original(candidate, changesets) do
    %{base: candidate["base"], head: candidate["head"], tree: candidate["tree"], changesets: Enum.map(changesets, & &1["commit"])}
  end

  defp valid_changesets?([_ | _] = items) when is_list(items) and length(items) <= 32 do
    Enum.all?(items, &changeset?/1) and
      Enum.uniq_by(items, & &1["id"]) == items and Enum.uniq_by(items, & &1["commit"]) == items
  end

  defp valid_changesets?(_), do: false

  defp changeset?(%{"id" => id, "commit" => sha} = change) when map_size(change) == 2 do
    is_binary(id) and byte_size(id) in 1..512 and String.valid?(id) and not Regex.match?(~r/[\x00-\x1f\x7f]/u, id) and sha?(sha)
  end

  defp changeset?(_), do: false

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
  defp acknowledged(payload, status), do: {:ok, Map.put(payload, "status", status)}
end
