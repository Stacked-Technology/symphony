defmodule SymphonyElixir.BatchFailureRouting do
  @moduledoc """
  Translate a trusted fixed-base BatchIsolation result into delivery decisions.

  A release list is present only after final exact-combination revalidation.
  An interaction identifies a failing combination, not a guilty member of its
  passing prefix. Inconclusive checks never assign blame or produce a release.

  Submitters and log references must come from trusted coordinator records.
  A validator may point at an opaque registered key with `{:log_ref, key}`;
  other reasons and log contents are not carried into routing decisions.
  This adapter does not deliver messages, mutate storage, or publish releases.
  """

  alias SymphonyElixir.BatchIsolation

  @type submission :: %{changeset: String.t(), issue_id: String.t(), worker_id: String.t()}
  @type route :: %{
          submission: submission(),
          kind: :fails_alone | :interaction,
          with_changesets: [String.t()],
          log_ref: String.t() | nil
        }
  @type hold :: %{kind: atom(), log_ref: String.t() | nil}
  @type decision :: %{
          release: [String.t()] | nil,
          routes: [route()],
          hold: hold() | nil,
          unresolved: [String.t()],
          validations: non_neg_integer()
        }

  @doc """
  Bind ordered changesets to submitted owners and derive an exact release list.

  Log values are opaque IDs of at most 160 bytes, never command lines, paths,
  URLs, or log text. Missing or invalid log references are omitted.
  """
  @spec route([submission()], {:ok, BatchIsolation.result()} | {:error, BatchIsolation.failure()}, map()) ::
          {:ok, decision()} | {:error, :invalid_routing_input}
  def route([_ | _] = submissions, result, trusted_logs) when is_integer(length(submissions)) and is_map(trusted_logs) do
    if Enum.all?(submissions, &valid_submission?/1) and Enum.uniq_by(submissions, & &1.changeset) == submissions do
      order = Enum.map(submissions, & &1.changeset)
      owners = Map.new(submissions, &{&1.changeset, Map.take(&1, [:changeset, :issue_id, :worker_id])})
      decide(result, order, owners, trusted_logs)
    else
      {:error, :invalid_routing_input}
    end
  end

  def route(_, _, _), do: {:error, :invalid_routing_input}

  defp decide({:ok, %{changesets: [_ | _] = passing, excluded: excluded, validations: count}}, order, owners, logs)
       when is_integer(length(passing)) and is_integer(count) and count > 0 do
    finish_result(passing, excluded, count, order, owners, logs)
  end

  defp decide({:error, {:no_passing_changesets, excluded, count}}, order, owners, logs)
       when is_integer(count) and count > 0 do
    finish_result([], excluded, count, order, owners, logs)
  end

  defp decide({:error, {:budget_exhausted, count}}, order, _owners, _logs) when is_integer(count) and count >= 0 do
    {:ok, held(order, :budget_exhausted, count, nil)}
  end

  defp decide({:error, {kind, reason, count}}, order, _owners, logs)
       when kind in [:validation_unavailable, :final_validation_failed] and is_integer(count) and count > 0 do
    {:ok, held(order, kind, count, trusted_log(reason, logs))}
  end

  defp decide({:error, {:invalid_validation_result, count}}, order, _owners, _logs) when is_integer(count) and count > 0 do
    {:ok, held(order, :invalid_validation_result, count, nil)}
  end

  defp decide(_, _, _, _), do: {:error, :invalid_routing_input}

  defp finish_result(passing, excluded, count, order, owners, logs) when is_integer(length(excluded)) do
    with true <- exact_order?(order, passing, excluded),
         {:ok, routes} <- build_routes(excluded, order, passing, owners, logs) do
      if passing == [] do
        {:ok, %{held([], :no_passing_changesets, count, nil) | routes: routes}}
      else
        {:ok, %{release: passing, routes: routes, hold: nil, unresolved: [], validations: count}}
      end
    else
      _ -> {:error, :invalid_routing_input}
    end
  end

  defp finish_result(_, _, _, _, _, _), do: {:error, :invalid_routing_input}

  defp exact_order?(order, passing, excluded) do
    rejected = for {id, _} <- excluded, do: id
    passed_ids = MapSet.new(passing)

    length(rejected) == length(excluded) and
      Enum.split_with(order, &MapSet.member?(passed_ids, &1)) == {passing, rejected}
  end

  defp build_routes(excluded, order, passing, owners, logs) do
    Enum.reduce_while(excluded, {:ok, []}, fn {id, verdict}, {:ok, acc} ->
      prior = order |> Enum.take_while(&(&1 != id)) |> Enum.filter(&(&1 in passing))

      case build_route(verdict, prior, Map.fetch!(owners, id), logs) do
        {:ok, route} -> {:cont, {:ok, [route | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, routes} -> {:ok, Enum.reverse(routes)}
      :error -> :error
    end
  end

  defp build_route({:fails_alone, reason}, _prior, submission, logs) do
    {:ok, %{submission: submission, kind: :fails_alone, with_changesets: [], log_ref: trusted_log(reason, logs)}}
  end

  defp build_route({:interaction, [_ | _] = prior, reason}, prior, submission, logs) do
    {:ok, %{submission: submission, kind: :interaction, with_changesets: prior, log_ref: trusted_log(reason, logs)}}
  end

  defp build_route(_, _, _, _), do: :error

  defp held(ids, kind, count, log) do
    %{release: nil, routes: [], unresolved: ids, hold: %{kind: kind, log_ref: log}, validations: count}
  end

  defp trusted_log({:log_ref, key}, logs) do
    value = Map.get(logs, key)
    if token?(key) and token?(value), do: value
  end

  defp trusted_log(_, _), do: nil

  defp valid_submission?(%{changeset: change, issue_id: issue, worker_id: worker}) do
    Enum.all?([change, issue, worker], &token?/1)
  end

  defp valid_submission?(_), do: false

  defp token?(value) when is_binary(value) and byte_size(value) in 1..160 do
    Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, value)
  end

  defp token?(_), do: false
end
