defmodule SymphonyElixir.ExecutionRegistryStore do
  @moduledoc """
  Single-writer, host-local durable storage for ExecutionRegistry.

  Explicitly initialize a new path once, then use `:open` on every restart.
  The parent directory must be private (0700) and isolated from workers,
  including workers running under the same UID. Existing files must be
  regular and private (0600). Do not recreate a missing or damaged journal
  to recover capacity: reconcile all outstanding providers instead.

  The compare-and-swap snapshot permits only one new active lease or one
  exact active-to-released transition per revision. Released IDs remain
  tombstones. An uncertain write freezes the owner until it is reopened and
  verified; the store never repairs, retries, or infers availability.
  """

  import Bitwise, only: [band: 2]
  use GenServer

  alias SymphonyElixir.ExecutionRegistry

  @revision {:execution_registry, 1}

  @type server :: GenServer.server()
  @type mode :: :initialize | :open
  @type snapshot :: ExecutionRegistry.entries()

  @spec start_link({Path.t(), mode()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args, name: __MODULE__)

  @spec load(server()) :: {:ok, non_neg_integer(), snapshot()} | :error
  def load(server), do: GenServer.call(server, :load)

  @spec compare_and_swap(server(), non_neg_integer(), snapshot()) :: :ok | :unknown
  def compare_and_swap(server, revision, entries), do: GenServer.call(server, {:compare_and_swap, revision, entries})

  @impl true
  def init({path, mode}) when is_binary(path) and mode in [:initialize, :open] do
    with true <- private_path?(path, mode),
         {:ok, table} <- :dets.open_file(__MODULE__, file: String.to_charlist(path), type: :set, repair: false) do
      open_snapshot(mode, table, path)
    else
      _ -> {:stop, :execution_registry_store_unavailable}
    end
  end

  def init(_), do: {:stop, :execution_registry_store_unavailable}

  @impl true
  def handle_call(:load, _from, %{held: true} = state), do: {:reply, :error, state}

  def handle_call(:load, _from, state), do: {:reply, {:ok, state.revision, state.entries}, state}

  def handle_call(
        {:compare_and_swap, revision, next},
        _from,
        %{revision: revision, held: false, entries: current} = state
      )
      when is_map(next) do
    if exact_change?(current, next) do
      persist(state, revision + 1, next)
    else
      {:reply, :unknown, state}
    end
  end

  def handle_call({:compare_and_swap, _, _}, _from, state), do: {:reply, :unknown, state}

  @impl true
  def terminate(_reason, %{table: table}), do: :dets.close(table)

  defp open_snapshot(mode, table, path) do
    case recover(mode, table, path) do
      {:ok, revision, entries} ->
        {:ok, %{table: table, revision: revision, entries: entries, held: false}}

      :error ->
        :dets.close(table)
        {:stop, :execution_registry_store_unavailable}
    end
  end

  defp recover(:initialize, table, path) do
    with :ok <- File.chmod(path, 0o600),
         :ok <- synchronize(table, 0, %{}) do
      {:ok, 0, %{}}
    else
      _ -> :error
    end
  end

  defp recover(:open, table, _path) do
    with 1 <- :dets.info(table, :size),
         [{@revision, revision, entries}] when is_integer(revision) and is_map(entries) <-
           :dets.lookup(table, @revision),
         true <- valid_history?(revision, entries) do
      {:ok, revision, entries}
    else
      _ -> :error
    end
  end

  defp persist(state, revision, entries) do
    case synchronize(state.table, revision, entries) do
      :ok -> {:reply, :ok, %{state | revision: revision, entries: entries}}
      _ -> {:reply, :unknown, %{state | held: true}}
    end
  end

  defp synchronize(table, revision, entries) do
    with :ok <- :dets.insert(table, {@revision, revision, entries}), do: :dets.sync(table)
  rescue
    ArgumentError -> :error
  end

  defp valid_history?(revision, entries) do
    Enum.all?(entries, &entry?/1) and
      revision == map_size(entries) + Enum.count(entries, fn {_id, {status, _}} -> status == :released end)
  end

  defp exact_change?(current, next) do
    Enum.reduce_while(next, 0, fn {id, entry}, changes ->
      case {Map.fetch(current, id), entry} do
        {{:ok, ^entry}, _} -> {:cont, changes}
        {:error, {:active, _}} when changes == 0 -> new_entry({id, entry})
        {{:ok, {:active, lease}}, {:released, lease}} when changes == 0 -> {:cont, 1}
        _ -> {:halt, :invalid}
      end
    end) == 1 and Enum.all?(current, fn {id, _} -> Map.has_key?(next, id) end)
  end

  defp new_entry(entry), do: if(entry?(entry), do: {:cont, 1}, else: {:halt, :invalid})

  defp entry?({id, {status, %{id: id, worker_id: worker, adapter: adapter, architecture: arch, isolation_pool: pool, slots: slots} = lease}})
       when status in [:active, :released] and map_size(lease) == 6 and is_atom(adapter) and not is_nil(adapter) and
              is_integer(slots) and slots > 0 do
    Enum.all?([id, worker, arch, pool], &label?/1)
  end

  defp entry?(_), do: false

  defp label?(value), do: is_binary(value) and byte_size(value) in 1..256 and String.valid?(value)

  defp private_path?(path, mode) do
    with true <- String.valid?(path) and Path.type(path) == :absolute and Path.expand(path) == path,
         {:ok, %File.Stat{type: :directory, mode: dir_mode}} <- File.lstat(Path.dirname(path)),
         true <- band(dir_mode, 0o777) == 0o700 do
      private_file?(File.lstat(path), mode)
    else
      _ -> false
    end
  end

  defp private_file?({:error, :enoent}, :initialize), do: true
  defp private_file?({:ok, %File.Stat{type: :regular, mode: mode}}, :open), do: band(mode, 0o777) == 0o600
  defp private_file?(_, _), do: false
end
