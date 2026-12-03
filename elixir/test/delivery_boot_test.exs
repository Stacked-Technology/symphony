defmodule SymphonyElixir.DeliveryBootTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Application, as: Runtime
  alias SymphonyElixir.DeliveryBoot
  alias SymphonyElixir.DeliveryLoop

  @repo "example/project"
  @target "release/v1.2"
  @invalid {:error, :invalid_delivery_loop_configuration}

  test "leaves default runtime and explicitly disabled entries unchanged" do
    assert {:ok, []} = DeliveryBoot.child_specs(nil)
    assert {:ok, []} = DeliveryBoot.child_specs([])
    assert {:ok, []} = DeliveryBoot.child_specs([[enabled: false]])

    children = Supervisor.which_children(SymphonyElixir.Supervisor)
    refute Enum.any?(children, fn {id, _, _, _} -> match?({DeliveryLoop, _, _}, id) end)
  end

  test "gives each explicitly enabled scope its own supervisor identity" do
    config = entry()
    next = entry(%{repository: @repo, target: "integration"})
    assert {:ok, [first, second]} = DeliveryBoot.child_specs([config, next])

    assert %{
             id: {DeliveryLoop, @repo, @target},
             start: {DeliveryLoop, :start_link, [opts]},
             restart: :transient
           } = first

    assert second.id == {DeliveryLoop, @repo, "integration"}
    assert opts[:settings].scope == %{repository: @repo, target: @target}
    assert opts[:enabled] == true
  end

  test "rejects ambiguous or malformed declarations as one batch" do
    valid = entry()
    duplicate = entry(%{repository: "EXAMPLE/project", target: @target})
    assert {:error, :duplicate_delivery_loop_owner} = DeliveryBoot.child_specs([valid, duplicate])

    for malformed <- [
          %{enabled: true},
          List.duplicate(valid, 33),
          [valid | :invalid],
          [Keyword.delete(valid, :enabled)],
          [valid ++ [enabled: true]],
          [[enabled: :yes]],
          [[irrelevant: true]],
          [Keyword.put(valid, :interval_ms, 0)],
          [Keyword.put(valid, :timeout_ms, 300_001)],
          [Keyword.put(valid, :adapters, nil)],
          [Keyword.put(valid, :adapters, Map.delete(valid[:adapters], :claim))],
          [put_in(valid, [:settings, :mode], :traditional_pr)],
          [put_in(valid, [:settings, :batch_size], 33)],
          [entry(%{repository: "../project", target: @target})],
          [entry(%{repository: @repo, target: "@{-1}"})],
          [valid, [enabled: true]]
        ] do
      assert @invalid = DeliveryBoot.child_specs(malformed)
    end
  end

  test "application rejects invalid boot config before starting any new child" do
    previous = Application.fetch_env(:symphony_elixir, :delivery_loops)
    original = Process.whereis(SymphonyElixir.Supervisor)
    Application.put_env(:symphony_elixir, :delivery_loops, [[enabled: true]])

    try do
      assert @invalid = Runtime.start_runtime()
      assert Process.whereis(SymphonyElixir.Supervisor) == original
    after
      restore(previous)
    end
  end

  defp restore({:ok, previous}), do: Application.put_env(:symphony_elixir, :delivery_loops, previous)
  defp restore(:error), do: Application.delete_env(:symphony_elixir, :delivery_loops)

  defp entry(scope \\ %{repository: @repo, target: @target}) do
    [
      enabled: true,
      settings: %{scope: scope, mode: :batch_pr, batch_size: 2},
      adapters: %{
        load: fn _, _ -> :unused end,
        prepare: fn _, _, _ -> :unused end,
        validate: fn _, _ -> :unused end,
        record_failures: fn _, _, _ -> :unused end,
        claim: fn _, _ -> :unused end,
        publish: fn _, _ -> :unused end,
        reconcile: fn _, _ -> :unused end,
        finish: fn _, _, _ -> :unused end
      }
    ]
  end
end
