defmodule SymphonyElixir.IntegrationPlannerTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.IntegrationPlanner

  test "uses a deterministic priority order and schedules prerequisites first" do
    changes = [
      change("urgent", 99, ["prerequisite"]),
      change("beta", 10),
      change("prerequisite", 10, ["verified"]),
      change("alpha", 10),
      change("low", 1)
    ]

    assert {:ok, plan} = IntegrationPlanner.plan(changes, MapSet.new(["verified"]), 4)
    assert Enum.map(plan.selected, & &1.id) == ["alpha", "beta", "prerequisite", "urgent"]
    assert plan.deferred == ["low"]
    assert plan.blocked == %{}
    assert {:ok, ^plan} = IntegrationPlanner.plan(Enum.reverse(changes), MapSet.new(["verified"]), 4)
  end

  test "reports missing dependencies and cycles separately from capacity deferrals" do
    changes = [
      change("a", 11, ["b", "not-present"]),
      change("b", 12, ["a", "done-before"]),
      change("c", 12, ["b"]),
      change("d", 12, ["another-missing", "root"]),
      change("e", 12, ["d"]),
      change("self", 9, ["self"]),
      change("root", 1),
      change("child", 2, ["root"])
    ]

    assert {:ok, plan} = IntegrationPlanner.plan(changes, MapSet.new(["done-before"]), 1)
    assert Enum.map(plan.selected, & &1.id) == ["root"]
    assert plan.deferred == ["child"]

    assert plan.blocked == %{
             "a" => %{cycle: true, missing_dependencies: ["not-present"]},
             "b" => %{cycle: true, missing_dependencies: ["not-present"]},
             "c" => %{cycle: true, missing_dependencies: ["not-present"]},
             "d" => %{cycle: false, missing_dependencies: ["another-missing"]},
             "e" => %{cycle: false, missing_dependencies: ["another-missing"]},
             "self" => %{cycle: true, missing_dependencies: []}
           }
  end

  test "reports shared-path risk in the selected order rather than blacklisting the changes" do
    rev = String.duplicate("b", 64)

    first = change("first", 2, [], ["lib/common.ex", "lib/common.ex", "lib/unique.ex"])
    second = %{change("second", 99, ["first"], ["lib/common.ex"]) | commit: rev}
    third = change("third", 1, [], ["lib/common.ex"])

    assert {:ok, %{selected: [^first, ^second], overlap: %{"lib/common.ex" => ["first", "second"]}}} =
             IntegrationPlanner.plan([first, third, second], MapSet.new(), 2)
  end

  test "rejects ambiguous IDs and malformed changeset identity" do
    x = change("x", 1)
    completed = MapSet.new()

    for {queue, done, max} <- [
          {[x, x], completed, 2},
          {[x], MapSet.new(["x"]), 2},
          {[x], MapSet.new([nil]), 2},
          {[x], completed, 0},
          {[x], ["not verified"], 2},
          {[nil], completed, 2},
          {[%{x | commit: "branch"}], completed, 2},
          {[%{x | dependencies: [""]}], completed, 2},
          {[%{x | paths: ["/outside"]}], completed, 2},
          {[%{x | paths: ["a/../outside"]}], completed, 2}
        ] do
      assert {:error, :invalid_plan} = IntegrationPlanner.plan(queue, done, max)
    end
  end

  defp change(id, priority, deps \\ [], paths \\ []) do
    %{id: id, priority: priority, dependencies: deps, paths: paths, commit: String.duplicate("a", 40)}
  end
end
