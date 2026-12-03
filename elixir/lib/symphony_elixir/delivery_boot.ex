defmodule SymphonyElixir.DeliveryBoot do
  @moduledoc """
  Build opt-in delivery child specs from trusted application configuration.

  Set `:symphony_elixir, :delivery_loops` to a list of keyword lists, each
  containing `enabled: true`, `settings: %{mode: :batch_pr | :local_first,
  scope: %{repository: "owner/repo", target: "branch"}, batch_size: 1..32}`,
  and the trusted `DeliveryCycle` adapter callbacks. Optional
  `interval_ms` and `timeout_ms` override the loop defaults.

  Leave the setting unset or empty to keep upstream behavior. An entry with
  `enabled: false` registers no child. Active entries use a unique
  repository/target child ID and the loop's single-owner registration.
  Duplicate or invalid configuration rejects startup before any child runs.
  Do not put these adapters in a worker workflow, hook, or agent environment.
  """

  alias SymphonyElixir.DeliveryLoop
  alias SymphonyElixir.GitHub.BranchName

  @allowed [:enabled, :settings, :adapters, :interval_ms, :timeout_ms]
  @callbacks [load: 2, prepare: 3, validate: 2, record_failures: 3, claim: 2, publish: 2, reconcile: 2, finish: 3]
  @max_loops 32

  @doc "Validate all entries and produce child specs without starting a service."
  @spec child_specs(term()) :: {:ok, [Supervisor.child_spec()]} | {:error, atom()}
  def child_specs(nil), do: {:ok, []}

  def child_specs(entries) when is_integer(length(entries)) and length(entries) <= @max_loops do
    entries
    |> Enum.reduce_while({:ok, MapSet.new(), []}, &append_child/2)
    |> case do
      {:ok, _, children} -> {:ok, Enum.reverse(children)}
      {:error, _} = error -> error
    end
  end

  def child_specs(_), do: {:error, :invalid_delivery_loop_configuration}

  defp append_child(entry, {:ok, owners, children}) do
    case parse(entry) do
      :disabled ->
        {:cont, {:ok, owners, children}}

      {:ok, repo, target, opts} ->
        owner = {String.downcase(repo), target}
        child = Supervisor.child_spec({DeliveryLoop, opts}, id: {DeliveryLoop, repo, target})

        if MapSet.member?(owners, owner) do
          {:halt, {:error, :duplicate_delivery_loop_owner}}
        else
          {:cont, {:ok, MapSet.put(owners, owner), [child | children]}}
        end

      :invalid ->
        {:halt, {:error, :invalid_delivery_loop_configuration}}
    end
  end

  defp parse(entry) do
    with true <- Keyword.keyword?(entry),
         keys = Keyword.keys(entry),
         true <- Enum.uniq(keys) == keys and Enum.all?(keys, &(&1 in @allowed)) do
      case Keyword.fetch(entry, :enabled) do
        {:ok, false} -> :disabled
        {:ok, true} -> parse_enabled(entry)
        _ -> :invalid
      end
    else
      _ -> :invalid
    end
  end

  defp parse_enabled(opts) do
    with %{mode: mode, scope: %{repository: repo, target: target}, batch_size: batch_size}
         when mode in [:batch_pr, :local_first] and batch_size in 1..32 <- opts[:settings],
         true <- repository?(repo) and BranchName.valid?(target),
         adapters when is_map(adapters) <- opts[:adapters],
         true <- Enum.all?(@callbacks, fn {key, arity} -> is_function(adapters[key], arity) end),
         true <- Keyword.get(opts, :interval_ms, 5_000) in 1..600_000,
         true <- Keyword.get(opts, :timeout_ms, 30_000) in 1..300_000 do
      settings = %{mode: mode, scope: %{repository: repo, target: target}, batch_size: batch_size}
      {:ok, repo, target, Keyword.put(opts, :settings, settings)}
    else
      _ -> :invalid
    end
  end

  defp repository?(repo) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)
  end
end
