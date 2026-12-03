defmodule SymphonyElixir.IntegrationPlanner do
  @moduledoc """
  Select a bounded batch from ready changesets without mutating Git or the queue.

  The caller supplies the verified completed task IDs. Among eligible work, a
  higher priority wins; equal priorities are ordered by ID. A prerequisite is
  always scheduled before its dependants, regardless of their relative priority.
  Shared paths are reported as risk, not rejected. Integrators must independently
  check for actual conflicts and validate the resulting tree.
  """

  @type changeset :: %{
          id: String.t(),
          commit: String.t(),
          paths: [String.t()],
          dependencies: [String.t()],
          priority: integer()
        }
  @type block :: %{missing_dependencies: [String.t()], cycle: boolean()}
  @type batch :: %{
          selected: [changeset()],
          deferred: [String.t()],
          blocked: %{optional(String.t()) => block()},
          overlap: %{optional(String.t()) => [String.t()]}
        }

  @doc """
  Select at most `limit` changesets; report runnable work beyond the limit
  separately from work held by an unresolved prerequisite or dependency cycle.
  A blocked task's reason includes reachable missing dependencies and whether
  its dependency chain reaches a cycle.
  """
  @spec plan(term(), term(), term()) :: {:ok, batch()} | {:error, :invalid_plan}
  def plan(changesets, %MapSet{} = completed, limit)
      when is_list(changesets) and is_integer(limit) and limit > 0 do
    with true <- Enum.all?(completed, &identifier?/1) and Enum.all?(changesets, &changeset?/1),
         by_id <- Map.new(changesets, &{&1.id, &1}),
         true <- map_size(by_id) == length(changesets),
         false <- Enum.any?(changesets, &MapSet.member?(completed, &1.id)) do
      {runnable, held, resolved} = schedule(by_id, completed, [])
      {selected, deferred} = Enum.split(runnable, limit)

      {:ok,
       %{
         selected: selected,
         deferred: Enum.map(deferred, & &1.id),
         blocked: blockers(held, resolved),
         overlap: overlap(selected)
       }}
    else
      _ -> {:error, :invalid_plan}
    end
  end

  def plan(_, _, _), do: {:error, :invalid_plan}

  defp schedule(remaining, completed, ordered) do
    next =
      remaining
      |> Map.values()
      |> Enum.filter(fn change -> Enum.all?(change.dependencies, &MapSet.member?(completed, &1)) end)
      |> Enum.min_by(&{-&1.priority, &1.id}, fn -> nil end)

    case next do
      nil -> {Enum.reverse(ordered), remaining, completed}
      %{id: id} -> schedule(Map.delete(remaining, id), MapSet.put(completed, id), [next | ordered])
    end
  end

  defp blockers(held, completed) do
    Map.new(held, fn {id, _change} ->
      {_, missing, cycle} = walk(id, held, completed, MapSet.new(), {MapSet.new(), MapSet.new(), false})
      {id, %{missing_dependencies: Enum.sort(missing), cycle: cycle}}
    end)
  end

  defp walk(id, held, completed, active, {visited, missing, cycle} = result) do
    cond do
      MapSet.member?(active, id) ->
        {visited, missing, true}

      MapSet.member?(visited, id) or MapSet.member?(completed, id) ->
        result

      not is_map_key(held, id) ->
        {visited, MapSet.put(missing, id), cycle}

      true ->
        active = MapSet.put(active, id)
        result = {MapSet.put(visited, id), missing, cycle}
        Enum.reduce(held[id].dependencies, result, &walk(&1, held, completed, active, &2))
    end
  end

  defp overlap(selected) do
    selected
    |> Enum.reduce(%{}, fn %{id: id, paths: paths}, seen ->
      Enum.reduce(Enum.uniq(paths), seen, &Map.update(&2, &1, [id], fn prior -> [id | prior] end))
    end)
    |> Map.reject(fn {_path, ids} -> length(ids) == 1 end)
    |> Map.new(fn {path, ids} -> {path, Enum.reverse(ids)} end)
  end

  defp changeset?(%{id: id, commit: commit, paths: paths, dependencies: deps, priority: priority}) do
    identifier?(id) and commit?(commit) and is_integer(priority) and is_list(paths) and Enum.all?(paths, &path?/1) and
      is_list(deps) and Enum.all?(deps, &identifier?/1)
  end

  defp changeset?(_), do: false

  defp identifier?(value), do: is_binary(value) and byte_size(value) > 0 and not String.contains?(value, <<0>>)

  defp commit?(value), do: is_binary(value) and Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, value)

  defp path?(path) do
    identifier?(path) and Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."]))
  end
end
