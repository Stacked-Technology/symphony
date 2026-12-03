defmodule SymphonyElixir.BatchIsolation do
  @moduledoc """
  Split a failing ordered batch using a caller-supplied validator.

  Visit the left half first and keep passing changes as a prefix for subsequent
  checks. A singleton that fails with the prefix but passes alone is deferred
  with the prefix it failed against. This identifies a failing combination;
  the prefix may contain changes unrelated to the failure.

  Validation receives the full ordered list for each attempt against the same
  base. Keep the base and validation policy fixed for the duration of a run.
  Only use `{:error, reason}` for a conclusive candidate failure; use
  `{:unavailable, reason}` for infrastructure failures or inconclusive checks.
  """

  @type changeset :: term()
  @type validator :: ([changeset()] -> :ok | {:error, term()} | {:unavailable, term()})
  @type exclusion :: {changeset(), {:fails_alone, term()} | {:interaction, [changeset()], term()}}
  @type result :: %{changesets: [changeset()], excluded: [exclusion()], validations: pos_integer()}
  @type failure ::
          :invalid_request
          | {:budget_exhausted, non_neg_integer()}
          | {:no_passing_changesets, [exclusion()], pos_integer()}
          | {:validation_unavailable, term(), pos_integer()}
          | {:invalid_validation_result, pos_integer()}
          | {:final_validation_failed, term(), pos_integer()}

  defguardp valid_budget(budget) when is_integer(budget) and budget > 0

  @doc """
  Return the retained changes and exclusions in input order after a fresh check
  of the exact retained combination. Each validator call counts against
  `max_validations`, including singleton checks and final revalidation. A run
  that needs more calls than its budget allows or fails its final check returns
  no candidate.
  """
  @spec run([changeset()], validator(), pos_integer()) :: {:ok, result()} | {:error, failure()}
  def run([_ | _] = changesets, validate, max_validations)
      when is_integer(length(changesets)) and is_function(validate, 1) and valid_budget(max_validations) do
    state = %{accepted: [], excluded: [], validate: validate, validations: 0, max_validations: max_validations}

    with true <- Enum.uniq(changesets) == changesets,
         {:ok, state} <- isolate(changesets, state) do
      finalize(state)
    else
      false -> {:error, :invalid_request}
      {:error, _reason} = error -> error
    end
  end

  def run(_, _, _), do: {:error, :invalid_request}

  @doc """
  Split only between dependency groups. Dependencies include only selected
  prerequisites (in their original, earlier positions). The validator still
  receives the flat list in original order. In the result, groups are the
  units in `changesets`, exclusions and interaction prefixes.
  """
  @spec run([changeset()], validator(), pos_integer(), map()) :: {:ok, result()} | {:error, failure()}
  def run(changesets, validate, max_validations, dependencies) when is_function(validate, 1) do
    with {:ok, units} <- groups(changesets, dependencies) do
      run(units, fn selected -> validate.(ordered_members(changesets, selected)) end, max_validations)
    end
  end

  def run(_, _, _, _), do: {:error, :invalid_request}

  @doc false
  @spec groups([changeset()], map()) :: {:ok, [[changeset()]]} | {:error, :invalid_request}
  def groups([_ | _] = order, dependencies) when is_integer(length(order)) and is_map(dependencies) do
    with true <- Enum.uniq(order) == order and Enum.all?(Map.keys(dependencies), &(&1 in order)),
         {:ok, units} <- dependency_groups(order, dependencies) do
      positions = order |> Enum.with_index() |> Map.new()

      units =
        units
        |> Enum.map(fn ids -> Enum.filter(order, &MapSet.member?(ids, &1)) end)
        |> Enum.sort_by(&Map.fetch!(positions, hd(&1)))

      {:ok, units}
    else
      _ -> {:error, :invalid_request}
    end
  end

  def groups(_, _), do: {:error, :invalid_request}

  defp dependency_groups(order, dependencies) do
    order
    |> Enum.reduce_while({[], MapSet.new()}, fn id, {units, visited} ->
      with deps when is_integer(length(deps)) <- Map.get(dependencies, id, []),
           prereqs = MapSet.new(deps),
           true <- MapSet.subset?(prereqs, visited) do
        {related, separate} = Enum.split_with(units, &(not MapSet.disjoint?(&1, prereqs)))
        merged = Enum.reduce(related, MapSet.new([id]), &MapSet.union/2)
        {:cont, {[merged | separate], MapSet.put(visited, id)}}
      else
        _ -> {:halt, :invalid}
      end
    end)
    |> case do
      {units, _visited} -> {:ok, units}
      :invalid -> {:error, :invalid_request}
    end
  end

  defp ordered_members(order, groups) do
    selected = MapSet.new(Enum.flat_map(groups, &Function.identity/1))
    Enum.filter(order, &MapSet.member?(selected, &1))
  end

  defp isolate(changesets, state) do
    candidate = state.accepted ++ changesets

    with {:ok, verdict, state} <- check(candidate, state) do
      case verdict do
        :ok -> {:ok, %{state | accepted: candidate}}
        {:error, reason} -> split_or_exclude(changesets, reason, state)
      end
    end
  end

  defp split_or_exclude([change], reason, %{accepted: []} = state) do
    {:ok, exclude(state, change, {:fails_alone, reason})}
  end

  defp split_or_exclude([change], reason, state) do
    with {:ok, verdict, state} <- check([change], state) do
      exclusion =
        case verdict do
          :ok -> {:interaction, state.accepted, reason}
          {:error, single_reason} -> {:fails_alone, single_reason}
        end

      {:ok, exclude(state, change, exclusion)}
    end
  end

  defp split_or_exclude(changesets, _reason, state) do
    {left, right} = Enum.split(changesets, div(length(changesets), 2))

    with {:ok, state} <- isolate(left, state) do
      isolate(right, state)
    end
  end

  defp exclude(state, change, reason), do: %{state | excluded: [{change, reason} | state.excluded]}

  defp finalize(%{accepted: []} = state) do
    {:error, {:no_passing_changesets, Enum.reverse(state.excluded), state.validations}}
  end

  defp finalize(state) do
    with {:ok, verdict, state} <- check(state.accepted, state) do
      case verdict do
        :ok ->
          result = %{changesets: state.accepted, excluded: Enum.reverse(state.excluded), validations: state.validations}
          {:ok, result}

        {:error, reason} ->
          {:error, {:final_validation_failed, reason, state.validations}}
      end
    end
  end

  defp check(_candidate, %{validations: limit, max_validations: limit}), do: {:error, {:budget_exhausted, limit}}

  defp check(candidate, state) do
    validations = state.validations + 1
    next = %{state | validations: validations}

    case state.validate.(candidate) do
      :ok -> {:ok, :ok, next}
      {:error, _reason} = verdict -> {:ok, verdict, next}
      {:unavailable, reason} -> {:error, {:validation_unavailable, reason, validations}}
      _ -> {:error, {:invalid_validation_result, validations}}
    end
  end
end
