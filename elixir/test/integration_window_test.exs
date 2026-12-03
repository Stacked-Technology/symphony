defmodule SymphonyElixir.IntegrationWindowTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.IntegrationWindow, as: Window

  @policy %{
    max_batch: 4,
    max_wait_ms: 10,
    budget: 20,
    default_cost: %{validation: 3, conflict: 4},
    component_costs: %{"db" => %{validation: 10, conflict: 7}}
  }
  @availability %{now_ms: 100, available_slots: 1}

  test "waits to accumulate changes until the oldest deadline" do
    changes = [change("a", 97), change("b", 94)]
    assert Window.decide(changes, @policy, @availability) == {:wait, {:until_ms, 104}}

    assert {:start, %{selected: ["a", "b"], reason: :max_wait}} =
             Window.decide(changes, @policy, %{@availability | now_ms: 104})
  end

  test "an urgent item starts its bounded prefix, not later work" do
    changes = [change("a", 100), %{change("fix", 100) | urgent: true}, change("later", 100)]
    assert {:start, %{selected: ["a", "fix"], reason: :urgent}} = Window.decide(changes, @policy, @availability)

    assert {:start, %{selected: ["a"], reason: :urgent}} =
             Window.decide(changes, %{@policy | max_batch: 1}, @availability)
  end

  test "shares validation cost and budgets growing component overlap" do
    change = fn id -> %{change(id, 100) | components: ["db"]} end
    changes = Enum.map(["a", "b", "c"], change)

    assert {:start, %{selected: ["a", "b"], reason: :cost_boundary, validation_cost: 10, conflict_cost: 7}} =
             Window.decide(changes, @policy, @availability)

    assert {:start, %{selected: ["a", "b", "c"], validation_cost: 10, conflict_cost: 21, reason: :full}} =
             Window.decide(changes, %{@policy | max_batch: 3, budget: 31}, @availability)

    assert {:start, %{selected: ["a"], validation_cost: 10, reason: :cost_boundary}} =
             Window.decide(changes, %{@policy | budget: 0}, @availability)
  end

  test "empty, unavailable and invalid input have distinct outcomes" do
    assert Window.decide([], @policy, @availability) == {:wait, :empty}
    assert Window.decide([change("fix", 90)], @policy, %{@availability | available_slots: 0}) == {:wait, :no_slots}
    assert Window.decide([change("future", 101)], @policy, @availability) == {:error, :invalid_window}
    assert Window.decide([change("same", 99), change("same", 98)], @policy, @availability) == {:error, :invalid_window}
    assert Window.decide([:invalid], @policy, @availability) == {:error, :invalid_window}
    assert Window.decide([], %{@policy | default_cost: :bad}, @availability) == {:error, :invalid_window}
    assert Window.decide([], %{}, @availability) == {:error, :invalid_window}
    assert Window.decide([], @policy, %{}) == {:error, :invalid_window}
  end

  test "only a coherent prior exact commit and tree permits opt-in speculation, never release" do
    base = snapshot("a", "b")
    target = snapshot("c", "d")
    predecessor = %{base: base, candidate: target}

    assert Window.speculate(false, base, predecessor, target) == {:wait, :disabled}
    assert Window.speculate(true, base, nil, target) == {:wait, :unproven_predecessor}
    assert Window.speculate(true, base, predecessor, %{target | tree: base.tree}) == {:wait, :unproven_predecessor}
    assert Window.speculate(true, base, %{predecessor | candidate: base}, base) == {:wait, :unproven_predecessor}
    assert {:ok, speculation} = Window.speculate(true, base, predecessor, target)
    assert speculation.release_evidence == false
    assert Window.reconcile(speculation, base) == :waiting
    assert Window.reconcile(speculation, target) == :replan
    assert Window.reconcile(speculation, %{target | tree: base.tree}) == :invalidate
    assert Window.reconcile(speculation, snapshot("e", "d")) == :invalidate
    assert Window.reconcile(%{speculation | release_evidence: true}, target) == :invalidate
  end

  defp change(id, time), do: %{id: id, queued_at_ms: time, urgent: false, components: ["default"]}
  defp snapshot(head, tree), do: %{head: String.duplicate(head, 40), tree: String.duplicate(tree, 40)}
end
