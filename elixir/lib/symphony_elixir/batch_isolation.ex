defmodule SymphonyElixir.BatchIsolation do
  @moduledoc """
  Split a failing ordered batch using a caller-supplied validator.

  Visit the left half first and keep passing changes as a prefix for subsequent
  checks. A singleton that fails with the prefix but passes alone is deferred
  with the prefix it failed against. This identifies a failing combination;
  the prefix may contain changes unrelated to the failure.

  Validation receives the full ordered list for each attempt against the same
  base. Keep the base and validation policy fixed for the duration of a run.
  """

  @type changeset :: term()
  @type validator :: ([changeset()] -> :ok | {:error, term()})
  @type exclusion :: {changeset(), {:fails_alone, term()} | {:interaction, [changeset()], term()}}
  @type result :: %{changesets: [changeset()], excluded: [exclusion()], validations: pos_integer()}
  @type failure ::
          :invalid_request
          | {:budget_exhausted, non_neg_integer()}
          | {:no_passing_changesets, [exclusion()], pos_integer()}
          | {:final_validation_failed, term(), pos_integer()}

  @doc """
  Return the retained changes and exclusions in input order after a fresh check
  of the exact retained combination. Each validator call counts against
  `max_validations`, including singleton checks and final revalidation. A run
  that needs more calls than its budget allows or fails its final check returns
  no candidate.
  """
  @spec run([changeset()], validator(), pos_integer()) :: {:ok, result()} | {:error, failure()}
  def run(changesets, validate, max_validations) when length(changesets) > 0 and is_function(validate, 1) and is_integer(max_validations) and max_validations > 0 do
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
        :ok -> {:ok, %{changesets: state.accepted, excluded: Enum.reverse(state.excluded), validations: state.validations}}
        {:error, reason} -> {:error, {:final_validation_failed, reason, state.validations}}
      end
    end
  end

  defp check(_candidate, %{validations: limit, max_validations: limit}), do: {:error, {:budget_exhausted, limit}}

  defp check(candidate, state) do
    {:ok, state.validate.(candidate), %{state | validations: state.validations + 1}}
  end
end
