defmodule SymphonyElixir.BatchFailureRouting do
  @moduledoc """
  Translate a trusted fixed-base BatchIsolation result into delivery decisions.

  A release list is present only after final exact-combination revalidation.
  An interaction identifies a failing combination, not a guilty member of its
  passing prefix. A dependency group is deferred together, with no verdict
  about its individual members. Inconclusive checks assign no blame.

  Submitters and log references must come from trusted coordinator records.
  A validator may point at an opaque registered key with `{:log_ref, key}`;
  other reasons and log contents are not carried into routing decisions.
  This adapter does not deliver messages, mutate storage, or publish releases.
  """

  alias SymphonyElixir.{BatchIsolation, ValidationLogEvidence}

  @type submission :: %{changeset: String.t(), issue_id: String.t(), worker_id: String.t()}
  @type route :: %{
          optional(:dependency_group) => [String.t()],
          submission: submission(),
          kind: :fails_alone | :interaction | :dependency_group,
          with_changesets: [String.t()],
          log_ref: String.t() | nil
        }
  @type trusted_logs :: map() | (String.t() -> String.t() | nil)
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
  URLs, or log text. A trusted resolver may look up records produced during
  probes. Missing or invalid log references are omitted.
  """
  @spec route([submission()], {:ok, BatchIsolation.result()} | {:error, BatchIsolation.failure()}, trusted_logs()) ::
          {:ok, decision()} | {:error, :invalid_routing_input}
  def route(submissions, result, trusted_logs), do: route_result(submissions, result, trusted_logs, :independent)

  @doc "Route a grouped result against the same trusted selected prerequisites used for isolation."
  @spec route([submission()], {:ok, BatchIsolation.result()} | {:error, BatchIsolation.failure()}, trusted_logs(), map()) ::
          {:ok, decision()} | {:error, :invalid_routing_input}
  def route(submissions, result, trusted_logs, dependencies) when is_map(dependencies),
    do: route_result(submissions, result, trusted_logs, dependencies)

  def route(_, _, _, _), do: {:error, :invalid_routing_input}

  defp route_result([_ | _] = submissions, result, logs, dependencies)
       when is_integer(length(submissions)) and (is_map(logs) or is_function(logs, 1)) do
    if Enum.all?(submissions, &valid_submission?/1) and Enum.uniq_by(submissions, & &1.changeset) == submissions do
      order = Enum.map(submissions, & &1.changeset)
      owners = Map.new(submissions, &{&1.changeset, Map.take(&1, [:changeset, :issue_id, :worker_id])})

      case units(order, dependencies) do
        {:ok, units} -> decide(result, units, {order, owners}, logs)
        _ -> {:error, :invalid_routing_input}
      end
    else
      {:error, :invalid_routing_input}
    end
  end

  defp route_result(_, _, _, _), do: {:error, :invalid_routing_input}

  defp units(order, :independent), do: {:ok, order}
  defp units(order, dependencies), do: BatchIsolation.groups(order, dependencies)

  defp decide({:ok, %{changesets: [_ | _] = passing, excluded: excluded, validations: count}}, units, ownership, logs)
       when is_integer(length(passing)) and is_integer(count) and count > 0 do
    finish_result(passing, excluded, count, units, ownership, logs)
  end

  defp decide({:error, {:no_passing_changesets, excluded, count}}, units, ownership, logs)
       when is_integer(count) and count > 0 do
    finish_result([], excluded, count, units, ownership, logs)
  end

  defp decide({:error, {:budget_exhausted, count}}, _units, {order, _}, _logs) when is_integer(count) and count >= 0 do
    {:ok, held(order, :budget_exhausted, count, nil)}
  end

  defp decide({:error, {kind, reason, count}}, _units, {order, _}, logs)
       when kind in [:validation_unavailable, :final_validation_failed] and is_integer(count) and count > 0 do
    {:ok, held(order, kind, count, trusted_log(reason, logs))}
  end

  defp decide({:error, {:invalid_validation_result, count}}, _units, {order, _}, _logs) when is_integer(count) and count > 0 do
    {:ok, held(order, :invalid_validation_result, count, nil)}
  end

  defp decide(_, _, _, _), do: {:error, :invalid_routing_input}

  defp finish_result(passing, excluded, count, units, {order, _} = ownership, logs) when is_integer(length(excluded)) do
    with true <- exact_order?(units, passing, excluded),
         {:ok, routes} <- build_routes(excluded, units, passing, ownership, logs) do
      case ordered_members(order, passing) do
        [] -> {:ok, %{held([], :no_passing_changesets, count, nil) | routes: routes}}
        release -> {:ok, %{release: release, routes: routes, hold: nil, unresolved: [], validations: count}}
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

  defp build_routes(excluded, units, passing, {order, owners}, logs) do
    Enum.reduce_while(excluded, {:ok, %{}}, fn {unit, verdict}, {:ok, routes} ->
      prior = units |> Enum.take_while(&(&1 != unit)) |> Enum.filter(&(&1 in passing))

      case exact_failure(verdict, prior) do
        {:ok, kind, prefix, reason} ->
          group = members(unit)
          context = ordered_members(order, [unit | prefix])
          additions = group_routes(group, kind, context, owners, trusted_log(reason, logs))
          {:cont, {:ok, Map.merge(routes, additions)}}

        :error ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, routes} -> {:ok, for(id <- order, is_map_key(routes, id), do: routes[id])}
      :error -> :error
    end
  end

  defp group_routes(group, kind, context, owners, log) do
    Map.new(group, fn id -> {id, build_route(group, kind, context, owners[id], log)} end)
  end

  defp exact_failure({:fails_alone, reason}, _prior), do: {:ok, :fails_alone, [], reason}
  defp exact_failure({:interaction, [_ | _] = prior, reason}, prior), do: {:ok, :interaction, prior, reason}
  defp exact_failure(_, _), do: :error

  defp build_route([id], kind, combination, submission, log) do
    %{submission: submission, kind: kind, with_changesets: List.delete(combination, id), log_ref: log}
  end

  defp build_route(group, _kind, combination, submission, log) do
    %{
      submission: submission,
      kind: :dependency_group,
      dependency_group: group,
      with_changesets: List.delete(combination, submission.changeset),
      log_ref: log
    }
  end

  defp ordered_members(order, units) do
    ids = MapSet.new(Enum.flat_map(units, &members/1))
    Enum.filter(order, &MapSet.member?(ids, &1))
  end

  defp members(group) when is_list(group), do: group
  defp members(id), do: [id]

  defp held(ids, kind, count, log) do
    %{release: nil, routes: [], unresolved: ids, hold: %{kind: kind, log_ref: log}, validations: count}
  end

  defp trusted_log({:log_ref, key}, logs) do
    with true <- token?(key),
         value <- resolve_log(logs, key),
         true <- token?(value) do
      value
    else
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp trusted_log(_, _), do: nil

  defp resolve_log(logs, key) when is_map(logs), do: Map.get(logs, key)
  defp resolve_log(logs, key), do: logs.(key)

  defp valid_submission?(%{changeset: change, issue_id: issue, worker_id: worker}) do
    Enum.all?([change, issue, worker], &token?/1)
  end

  defp valid_submission?(_), do: false

  defp token?(value), do: ValidationLogEvidence.reference?(value)
end
