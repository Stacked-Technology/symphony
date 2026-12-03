defmodule SymphonyElixir.ChangesetInventory do
  @moduledoc """
  Bind one coordinator-owned durable admission snapshot to retained Git objects.

  The ready envelope must come from the trusted operator launcher. It supplies
  exact admitted IDs and their immutable ChangesetStore keys or approved worker
  attempt identities, plus explicit durable excluded and completed IDs. An
  approved attempt is automatically picked up after intake; until then it is
  not runnable. Intake, worker claims, and unlisted commits do
  not grant admission. The bare store must mirror the trusted target in
  refs/heads and hold the same objects as the operator preparation checkout.

  The operator may include a `completed_commit` only from its pinned,
  verified success hook after importing the exact Git objects. On the first
  such report the inventory records it through the existing durable intake.
  Never pass raw worker output or worker-writable completion metadata here.

  The local target is checked before and after inventory; publication still
  has to verify the live target independently. Missing data or stale target
  holds this tick. Outstanding publication state is handled by DeliveryCycle.
  """

  alias SymphonyElixir.{ChangesetStore, DeliveryCycle, IntegrationPlanner}

  @spec load(ChangesetStore.t(), DeliveryCycle.scope(), term(), 1..128) ::
          {:ready, %{base: String.t(), eligible: [IntegrationPlanner.changeset()], completed: MapSet.t(String.t())}}
          | {:error, :unverified}
  def load(
        store,
        %{repository: repo, target: target} = scope,
        %{
          "scope" => %{"repository" => repo, "target" => target} = source_scope,
          "status" => "ready",
          "base" => base,
          "admitted" => admissions,
          "excluded" => excluded,
          "completed" => complete
        } = envelope,
        limit
      )
      when map_size(envelope) == 6 and map_size(source_scope) == 2 and limit in 1..128 do
    with true <- is_list(admissions) and length(admissions) <= limit,
         :ok <- ChangesetStore.verify_target(store, scope, base),
         {:ok, omitted} <- omitted(excluded, complete),
         {:ok, admitted} <- admissions(admissions),
         {:ok, eligible} <- bind(store, scope, base, admitted, omitted),
         :ok <- ChangesetStore.verify_target(store, scope, base) do
      {:ready, %{base: base, eligible: eligible, completed: MapSet.new(complete)}}
    else
      _ -> {:error, :unverified}
    end
  end

  def load(_, _, _, _), do: {:error, :unverified}

  defp omitted(excluded, complete) do
    if references?(excluded, 2048) and references?(complete, 2048) and
         MapSet.disjoint?(MapSet.new(excluded), MapSet.new(complete)) do
      {:ok, MapSet.new(excluded ++ complete)}
    else
      :error
    end
  end

  defp admissions(rows) do
    with {:ok, decoded} <- collect(rows, &admission/1),
         true <- Enum.uniq_by(decoded, & &1.id) == decoded and Enum.uniq_by(decoded, & &1.submission) == decoded do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  defp admission(%{"id" => id, "dependencies" => deps, "priority" => priority} = row)
       when priority in -1000..1000 do
    with true <- reference?(id) and references?(deps, 128),
         {:ok, identity, completion} <- submitted_identity(row) do
      {:ok, %{id: id, submission: identity, completion: completion, dependencies: deps, priority: priority}}
    else
      _ -> :error
    end
  end

  defp admission(_), do: :error

  defp submitted_identity(%{"key" => key} = row) when map_size(row) == 4,
    do: if(key?(key), do: {:ok, {:key, key}, nil}, else: :error)

  defp submitted_identity(%{"worker" => worker} = row) when map_size(row) == 4,
    do: if(reference?(worker), do: {:ok, {:worker, worker}, nil}, else: :error)

  defp submitted_identity(%{"worker" => worker, "completed_commit" => head} = row) when map_size(row) == 5 do
    if reference?(worker) and oid?(head), do: {:ok, {:worker, worker}, head}, else: :error
  end

  defp submitted_identity(_), do: :error

  defp bind(store, scope, base, admitted, omitted) do
    eligible = Enum.reject(admitted, &MapSet.member?(omitted, &1.id))

    with {:ok, workers} <- worker_keys(store, scope, base, eligible),
         context = {store, scope, base, workers},
         {:ok, keyed} <- resolve_keys(eligible, context, []),
         {:ok, changes} <- collect(keyed, &bind_record(&1, store, scope, base)),
         true <- Enum.uniq_by(changes, & &1.commit) == changes do
      {:ok, changes}
    else
      _ -> :error
    end
  end

  defp worker_keys(store, scope, base, admitted) do
    workers = for %{submission: {:worker, worker}} <- admitted, do: worker

    case workers do
      [] -> {:ok, %{}}
      _ -> ChangesetStore.submitted_workers(store, scope, base, MapSet.new(workers))
    end
  end

  defp resolve_keys([], _context, acc), do: {:ok, Enum.reverse(acc)}

  defp resolve_keys([%{submission: {:key, key}} = row | rest], context, acc),
    do: resolve_keys(rest, context, [{row, key} | acc])

  defp resolve_keys([%{submission: {:worker, worker}, completion: completion} = row | rest], context, acc) do
    case worker_submission(context, worker, completion) do
      {:ok, key} -> resolve_keys(rest, context, [{row, key} | acc])
      :waiting -> resolve_keys(rest, context, acc)
      :error -> :error
    end
  end

  defp worker_submission({_store, _scope, _base, workers}, worker, nil) do
    case workers do
      %{^worker => key} -> {:ok, key}
      _ -> :waiting
    end
  end

  defp worker_submission({store, %{target: target}, base, workers}, worker, head) do
    ref = "refs/heads/" <> target

    case workers do
      %{^worker => key} ->
        case ChangesetStore.fetch_changeset(store, key) do
          {:ok, %{head: ^head}} -> {:ok, key}
          _ -> :error
        end

      _ ->
        case ChangesetStore.intake(store, %{target: ref, base: base, head: head, worker: worker}) do
          {:ok, key} -> {:ok, key}
          _ -> :error
        end
    end
  end

  defp bind_record({admission, key}, store, scope, base) do
    case ChangesetStore.inventoried_changeset(store, key, scope, base) do
      {:ok, %{head: commit}, paths} ->
        {:ok, admission |> Map.drop([:submission, :completion]) |> Map.merge(%{commit: commit, paths: paths})}

      _ ->
        :error
    end
  end

  defp collect(values, decode) do
    values
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case decode.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp references?(items, limit) when is_list(items) and length(items) <= limit,
    do: Enum.uniq(items) == items and Enum.all?(items, &reference?/1)

  defp references?(_, _), do: false

  defp reference?(value) do
    is_binary(value) and byte_size(value) in 1..160 and String.valid?(value) and
      not Regex.match?(~r/[\x00-\x1f\x7f]/u, value)
  end

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
  defp key?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
end
