defmodule SymphonyElixir.ExecutionRegistryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ExecutionRegistry, as: Registry

  @request %{isolation_pool: "private", architecture: "arm64", slots: 1}

  setup do
    clock = start_supervised!({Agent, fn -> 100 end}, id: :clock)
    store = start_supervised!({Agent, fn -> {0, %{}} end}, id: :store)

    opts = %{
      clock: fn -> Agent.get(clock, & &1) end,
      stale_after_ms: 20,
      workers: [
        worker("mac", :local, "arm64", "private", :mac),
        worker("public", :local, "arm64", "public", :hosted),
        worker("linux", :local, "x86_64", "private", :linux),
        worker("burst", :cloud, "arm64", "private", :cloud)
      ],
      load: fn ->
        {revision, entries} = Agent.get(store, & &1)
        {:ok, revision, entries}
      end,
      compare_and_swap: fn revision, entries ->
        Agent.get_and_update(store, fn
          {^revision, _} -> {:ok, {revision + 1, entries}}
          existing -> {:unknown, existing}
        end)
      end
    }

    %{opts: opts, clock: clock, store: store}
  end

  test "atomic capacity and stable lease IDs", %{opts: opts} do
    {:ok, pid} = Registry.start_link(opts)
    assert Registry.heartbeat(pid, "mac", :mac, 100, 1, 0) == :ok

    results =
      ["first", "second"]
      |> Enum.map(fn id -> Task.async(fn -> Registry.reserve(pid, id, @request) end) end)
      |> Task.await_many()

    assert [{:ok, lease}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert {:wait, :no_eligible_worker} in results
    assert lease.adapter == :mac
    assert Registry.reserve(pid, lease.id, @request) == {:hold, :lease_already_recorded}
    assert Registry.release(pid, %{lease | worker_id: "public"}) == {:error, :lease_mismatch}
    assert Registry.release(pid, :bad) == {:error, :lease_mismatch}
    assert Registry.release(pid, lease) == :ok
    assert Registry.release(pid, lease) == :ok
    assert Registry.reserve(pid, lease.id, @request) == {:hold, :lease_already_recorded}
    assert {:ok, %{worker_id: "mac"}} = Registry.reserve(pid, "new", @request)
  end

  test "isolates pools and architecture, and uses opt-in cloud only", %{opts: opts} do
    {:ok, pid} = Registry.start_link(opts)
    assert Registry.heartbeat(pid, "public", :hosted, 100, 1, 0) == :ok
    assert Registry.heartbeat(pid, "linux", :linux, 100, 1, 0) == :ok
    assert Registry.heartbeat(pid, "burst", :cloud, 100, 1, 0) == :ok
    assert Registry.reserve(pid, "job", @request) == {:wait, :no_eligible_worker}
    assert {:ok, %{worker_id: "burst", adapter: :cloud}} = Registry.reserve(pid, "job", @request, cloud_burst: true)
    assert Registry.reserve(pid, "", @request) == {:error, :invalid_lease_id}
  end

  test "stale, future, replayed, mismatched and oversized readings do not grant capacity", %{opts: opts, clock: clock} do
    {:ok, pid} = Registry.start_link(opts)

    for {adapter, observed, free} <- [{:mac, 99, 1}, {:mac, 101, 1}, {:other, 100, 1}, {:mac, 100, 2}] do
      assert Registry.heartbeat(pid, "mac", adapter, observed, free, 0) == {:error, :invalid_heartbeat}
    end

    assert Registry.heartbeat(pid, "mac", :mac, 100, 1, 0) == :ok
    assert Registry.heartbeat(pid, "mac", :mac, 100, 1, 0) == {:error, :invalid_heartbeat}
    Agent.update(clock, fn _ -> 120 end)
    assert Registry.reserve(pid, "job", @request) == {:wait, :no_eligible_worker}
  end

  test "restart loads leased capacity and rejects heartbeats sampled before boot", %{opts: opts, clock: clock} do
    {:ok, old} = Registry.start_link(opts)
    assert Registry.heartbeat(old, "mac", :mac, 100, 1, 0) == :ok
    assert {:ok, lease} = Registry.reserve(old, "pending", @request)
    GenServer.stop(old)
    Agent.update(clock, fn _ -> 101 end)

    {:ok, new} = Registry.start_link(opts)
    assert Registry.reserve(new, "pending", @request) == {:hold, :lease_already_recorded}
    assert Registry.heartbeat(new, "mac", :mac, 100, 1, 0) == {:error, :invalid_heartbeat}
    assert Registry.reserve(new, "new", @request) == {:wait, :no_eligible_worker}
    assert Registry.heartbeat(new, "mac", :mac, 101, 1, 0) == :ok
    assert Registry.reserve(new, "new", @request) == {:wait, :no_eligible_worker}
    assert Registry.release(new, lease) == :ok
    assert {:ok, %{worker_id: "mac"}} = Registry.reserve(new, "new", @request)
  end

  test "ambiguous durable write blocks both reservations and releases", %{opts: opts, store: store} do
    {:ok, pid} =
      Registry.start_link(%{
        opts
        | compare_and_swap: fn revision, entries ->
            :ok = opts.compare_and_swap.(revision, entries)
            :unknown
          end
      })

    assert Registry.heartbeat(pid, "mac", :mac, 100, 1, 0) == :ok
    assert Registry.reserve(pid, "ambiguous", @request) == {:hold, :store_unknown}
    assert Registry.reserve(pid, "next", @request) == {:hold, :store_unknown}
    {_rev, %{"ambiguous" => {:active, lease}}} = Agent.get(store, & &1)
    assert Registry.release(pid, lease) == {:hold, :store_unknown}
    GenServer.stop(pid)
    {:ok, recovered} = Registry.start_link(opts)
    assert Registry.reserve(recovered, "ambiguous", @request) == {:hold, :lease_already_recorded}
  end

  test "an exception from the store also holds the registry", %{opts: opts} do
    {:ok, pid} = Registry.start_link(%{opts | compare_and_swap: fn _, _ -> raise "unavailable" end})
    assert Registry.heartbeat(pid, "mac", :mac, 100, 1, 0) == :ok
    assert Registry.reserve(pid, "first", @request) == {:hold, :store_unknown}
    assert Registry.reserve(pid, "second", @request) == {:hold, :store_unknown}
  end

  test "rejects unproven state or changed identity on boot", %{opts: opts, store: store} do
    assert Registry.init(%{}) == {:stop, :invalid_execution_registry_options}
    assert Registry.init(%{opts | workers: [:bad]}) == {:stop, :unverified_execution_registry_state}
    assert Registry.init(%{opts | workers: opts.workers ++ opts.workers}) == {:stop, :unverified_execution_registry_state}
    assert Registry.init(%{opts | load: fn -> :error end}) == {:stop, :unverified_execution_registry_state}
    assert Registry.init(%{opts | load: fn -> raise "unavailable" end}) == {:stop, :unverified_execution_registry_state}
    Agent.update(store, fn _ -> {1, %{"invalid" => :wrong}} end)
    assert Registry.init(opts) == {:stop, :unverified_execution_registry_state}
    {:ok, pid} = Registry.start_link(%{opts | load: fn -> {:ok, 0, %{}} end, compare_and_swap: fn _, _ -> :ok end})
    assert Registry.heartbeat(pid, "mac", :mac, 100, 1, 0) == :ok
    assert {:ok, lease} = Registry.reserve(pid, "work", @request)
    Agent.update(store, fn _ -> {1, %{"work" => {:active, %{lease | isolation_pool: "public"}}}} end)
    assert Registry.init(opts) == {:stop, :unverified_execution_registry_state}
  end

  defp worker(id, tier, arch, pool, adapter) do
    %{
      adapter: adapter,
      placement: %{
        id: id,
        tier: tier,
        architecture: arch,
        isolation_pool: pool,
        free_slots: 1,
        queue_depth: 0,
        cost_score: 0
      }
    }
  end
end
