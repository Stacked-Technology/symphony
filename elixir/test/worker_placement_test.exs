defmodule SymphonyElixir.WorkerPlacementTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.WorkerPlacement

  @request %{architecture: "linux/arm64", isolation_pool: "private", slots: 2}
  @local %{
    id: "local",
    tier: :local,
    architecture: "linux/arm64",
    isolation_pool: "private",
    free_slots: 2,
    queue_depth: 1,
    cost_score: 1
  }
  @cloud %{@local | id: "cloud", tier: :cloud, queue_depth: 0, cost_score: 0}

  test "requires exact architecture, isolation pool and available slots" do
    workers = [
      %{@local | id: "wrong-arch", architecture: "linux/amd64"},
      %{@local | id: "other-pool", isolation_pool: "public"},
      %{@local | id: "no-room", free_slots: 1}
    ]

    assert {:wait, :no_eligible_worker} = WorkerPlacement.choose(@request, workers)
    assert {:ok, @local} = WorkerPlacement.choose(@request, [@local | workers])
    assert {:wait, :no_eligible_worker} = WorkerPlacement.choose(@request, [])
  end

  test "cloud capacity is disabled by default and is only used if no local worker fits" do
    busy = %{@local | free_slots: 0}
    assert {:wait, :no_eligible_worker} = WorkerPlacement.choose(@request, [busy, @cloud])
    assert {:ok, @cloud} = WorkerPlacement.choose(@request, [busy, @cloud], cloud_burst: true)
    assert {:ok, @local} = WorkerPlacement.choose(@request, [@cloud, @local], cloud_burst: true)

    assert {:wait, :no_eligible_worker} =
             WorkerPlacement.choose(@request, [%{@cloud | isolation_pool: "public"}], cloud_burst: true)
  end

  test "compares cost, queue depth and requested cache locality using policy weights" do
    warm = Map.merge(@local, %{id: "warm", cost_score: 2, queue_depth: 2, cache_keys: ["cache"]})
    request = Map.put(@request, :cache_key, "cache")

    assert {:ok, @local} = WorkerPlacement.choose(request, [warm, @local])
    assert {:ok, ^warm} = WorkerPlacement.choose(request, [warm, @local], cache_miss_weight: 4)
    assert {:ok, @local} = WorkerPlacement.choose(@request, [warm, @local], cache_miss_weight: 4)

    assert {:ok, ^warm} =
             WorkerPlacement.choose(request, [warm, @local], cost_weight: 0, queue_weight: 0)
  end

  test "healthy worker inventory order does not affect ties" do
    first = %{@local | id: "first"}
    assert {:ok, ^first} = WorkerPlacement.choose(@request, [@local, first])
    assert {:ok, ^first} = WorkerPlacement.choose(@request, [first, @local])
  end

  test "fails closed on malformed requests, ambiguous inventory and unknown options" do
    assert {:error, :invalid_placement_input} = WorkerPlacement.choose(nil, [@local])

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(%{@request | slots: 0}, [@local])

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(Map.put(@request, :cache_key, nil), [@local])

    assert {:error, :invalid_placement_input} = WorkerPlacement.choose(@request, nil)
    assert {:error, :invalid_placement_input} = WorkerPlacement.choose(@request, [@local, @local])
    assert {:error, :invalid_placement_input} = WorkerPlacement.choose(@request, [nil])

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [%{@local | tier: :unknown}])

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [%{@local | queue_depth: -1}])

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [Map.put(@local, :cache_keys, :invalid)])

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [@local], cloud_burst: :yes)

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [@local], cost_weight: -1)

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [@local], unknown: true)

    assert {:error, :invalid_placement_input} =
             WorkerPlacement.choose(@request, [@local], cloud_burst: true, cloud_burst: false)
  end
end
