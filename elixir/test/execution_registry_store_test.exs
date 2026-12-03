defmodule SymphonyElixir.ExecutionRegistryStoreTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{ExecutionRegistry, ExecutionRegistryStore}

  @request %{architecture: "arm64", isolation_pool: "private", slots: 1}

  setup do
    path = Path.join(System.tmp_dir!(), "execution-store-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(path) end)
    {:ok, path: Path.join(path, "workers.dets")}
  end

  test "reopens exact leases and tombstones; refuse default reinitialization", %{path: path} do
    {:ok, first} = ExecutionRegistryStore.start_link({path, :initialize})
    assert {:ok, 0, %{}} = ExecutionRegistryStore.load(first)
    a = lease("first")
    b = lease("second")
    assert ExecutionRegistryStore.compare_and_swap(first, 0, %{"first" => {:active, a}}) == :ok
    active = %{"first" => {:active, a}, "second" => {:active, b}}
    assert ExecutionRegistryStore.compare_and_swap(first, 1, active) == :ok
    released = %{active | "first" => {:released, a}}
    assert ExecutionRegistryStore.compare_and_swap(first, 2, released) == :ok
    GenServer.stop(first)
    assert {:stop, :execution_registry_store_unavailable} = ExecutionRegistryStore.init({path, :initialize})

    {:ok, restarted} = ExecutionRegistryStore.start_link({path, :open})
    assert {:ok, 3, ^released} = ExecutionRegistryStore.load(restarted)
    assert ExecutionRegistryStore.compare_and_swap(restarted, 3, active) == :unknown
  end

  test "a revision race has exactly one winner", %{path: path} do
    {:ok, store} = ExecutionRegistryStore.start_link({path, :initialize})

    results =
      ["first", "second"]
      |> Enum.map(fn id ->
        Task.async(fn -> ExecutionRegistryStore.compare_and_swap(store, 0, %{id => {:active, lease(id)}}) end)
      end)
      |> Task.await_many()

    assert Enum.sort(results) == [:ok, :unknown]
    assert {:ok, 1, entries} = ExecutionRegistryStore.load(store)
    assert map_size(entries) == 1
  end

  test "only one exact normalized lease transition at a time", %{path: path} do
    {:ok, store} = ExecutionRegistryStore.start_link({path, :initialize})
    a = lease("a")
    active = %{"a" => {:active, a}}
    assert ExecutionRegistryStore.compare_and_swap(store, 0, active) == :ok

    for malformed <- [
          active,
          nil,
          %{},
          %{"a" => {:released, %{a | slots: 2}}},
          Map.put(active, "wrong-id", {:active, lease("b")}),
          Map.put(active, "b", {:released, lease("b")}),
          Map.merge(active, %{"b" => {:active, lease("b")}, "c" => {:active, lease("c")}}),
          %{"b" => {:active, lease("b")}}
        ] do
      assert ExecutionRegistryStore.compare_and_swap(store, 1, malformed) == :unknown
    end

    assert ExecutionRegistryStore.load(store) == {:ok, 1, active}
  end

  test "missing, corrupted or permissive paths fail closed without repair", %{path: path} do
    unavailable = {:stop, :execution_registry_store_unavailable}
    assert ExecutionRegistryStore.init(:invalid) == unavailable
    assert ExecutionRegistryStore.init({"relative", :initialize}) == unavailable
    assert ExecutionRegistryStore.init({path, :open}) == unavailable
    refute File.exists?(path)

    File.chmod!(Path.dirname(path), 0o777)
    assert ExecutionRegistryStore.init({path, :initialize}) == unavailable
    File.chmod!(Path.dirname(path), 0o700)

    File.write!(path, "not a DETS file")
    File.chmod!(path, 0o644)
    assert ExecutionRegistryStore.init({path, :open}) == unavailable
    File.chmod!(path, 0o600)
    assert ExecutionRegistryStore.init({path, :open}) == unavailable
    assert File.read!(path) == "not a DETS file"
  end

  test "rejects a well-formed DETS file with a malformed or inconsistent snapshot", %{path: path} do
    for record <- [
          {{:execution_registry, 1}, 17, %{}},
          {{:execution_registry, 1}, 1, %{"a" => {:active, lease("b")}}},
          {:unexpected, 0, %{}}
        ] do
      {:ok, table} = :dets.open_file(:execution_registry_invalid_fixture, file: String.to_charlist(path))
      :ok = :dets.insert(table, record)
      :ok = :dets.close(table)
      File.chmod!(path, 0o600)

      assert ExecutionRegistryStore.init({path, :open}) == {:stop, :execution_registry_store_unavailable}
      File.rm!(path)
    end
  end

  test "uncertain write freezes the owner and cannot disclose claimed capacity", %{path: path} do
    {:ok, store} = ExecutionRegistryStore.start_link({path, :initialize})
    original = :sys.get_state(store)
    :sys.replace_state(store, &%{&1 | table: :unavailable_execution_registry})
    assert ExecutionRegistryStore.compare_and_swap(store, 0, %{"a" => {:active, lease("a")}}) == :unknown
    assert ExecutionRegistryStore.load(store) == :error
    assert ExecutionRegistryStore.compare_and_swap(store, 0, %{"a" => {:active, lease("a")}}) == :unknown
    :sys.replace_state(store, &%{&1 | table: original.table})
    GenServer.stop(store)
    {:ok, restarted} = ExecutionRegistryStore.start_link({path, :open})
    assert ExecutionRegistryStore.load(restarted) == {:ok, 0, %{}}
  end

  test "consumed unchanged by actual ExecutionRegistry callbacks", %{path: path} do
    {:ok, store} = ExecutionRegistryStore.start_link({path, :initialize})

    worker = %{
      adapter: :local_validation,
      placement: %{
        id: "mac",
        tier: :local,
        architecture: "arm64",
        isolation_pool: "private",
        free_slots: 1,
        queue_depth: 0,
        cost_score: 0
      }
    }

    {:ok, registry} =
      ExecutionRegistry.start_link(%{
        workers: [worker],
        clock: fn -> 100 end,
        stale_after_ms: 50,
        load: fn -> ExecutionRegistryStore.load(store) end,
        compare_and_swap: &ExecutionRegistryStore.compare_and_swap(store, &1, &2)
      })

    assert ExecutionRegistry.heartbeat(registry, "mac", :local_validation, 100, 1, 0) == :ok
    assert {:ok, lease} = ExecutionRegistry.reserve(registry, "exact", @request)
    assert ExecutionRegistryStore.load(store) == {:ok, 1, %{"exact" => {:active, lease}}}
    assert ExecutionRegistry.release(registry, lease) == :ok
    assert ExecutionRegistryStore.load(store) == {:ok, 2, %{"exact" => {:released, lease}}}
  end

  defp lease(id) do
    Map.merge(@request, %{id: id, worker_id: "mac", adapter: :local_validation})
  end
end
