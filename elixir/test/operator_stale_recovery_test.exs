defmodule SymphonyElixir.OperatorStaleRecoveryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.OperatorStaleRecovery

  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @new_base String.duplicate("d", 40)
  @refs Enum.map(1..9, &String.duplicate(Integer.to_string(&1), 40))
  @scope %{"repository" => "example/project", "target" => "delivery/integration"}
  @candidate Map.merge(@scope, %{"number" => 8, "base" => @base, "head" => @head, "tree" => @tree})
  @settings %{checkout: "/fake/owned/checkout", identity: %{name: "Symphony", email: "symphony@example.com", timestamp: 1}}
  @changes Enum.map(Enum.take(@refs, 6), &%{"id" => "issue-#{String.first(&1)}", "commit" => &1})
  [one, two, three, four, five, six, replacement | _] = @refs

  @outcomes %{
    candidate: %{base: @new_base, head: @head, tree: @tree, changesets: [replacement]},
    rebased: [%{original: one, commit: replacement}],
    conflicts: [two],
    already_integrated: [three],
    unchanged: [four],
    blocked: [%{original: five, prerequisites: [two]}],
    interactions: [%{original: six, with: [one, two]}]
  }

  test "requeues only after exact local outputs partition all originals and a second stale proof" do
    [one, _, _, _, _, _, replacement | _] = @refs
    owner = self()

    request = fn
      "progress_rebase_plan", params ->
        planned(params)

      "progress_requeue", params ->
        send(owner, {:requeue, params})
        {:ok, Map.put(params, "status", "requeued")}
    end

    rebase = fn checkout, original, new_base, identity ->
      assert checkout == @settings.checkout
      assert identity == @settings.identity
      assert new_base == @new_base
      assert original == %{base: @base, head: @head, tree: @tree, changesets: Enum.map(@changes, & &1["commit"])}
      {:ok, @outcomes}
    end

    assert :requeued == invoke(&prove/0, request, rebase)
    assert_received {:requeue, %{"new_base" => @new_base, "rebuilt" => %{"changesets" => [^replacement]}} = result}
    assert result["changesets"] == @changes
    assert result["replacements"] == [%{"id" => "issue-1", "original" => one, "rebased" => replacement}]
    assert Enum.map(result["issues"], & &1["kind"]) == ~w(conflict already_integrated unchanged blocked interaction)
    assert List.last(result["issues"])["related"] == Enum.take(@changes, 2)
  end

  test "all-conflicts can retire only after exact CAS including every route, none marked done" do
    commits = Enum.map(@changes, & &1["commit"])

    outcomes = %{
      @outcomes
      | candidate: nil,
        rebased: [],
        conflicts: commits,
        already_integrated: [],
        unchanged: [],
        blocked: [],
        interactions: []
    }

    owner = self()

    request = fn
      "progress_rebase_plan", params ->
        planned(params)

      "progress_requeue", params ->
        send(owner, {:requeue, params})
        {:ok, Map.put(params, "status", "requeued")}
    end

    assert :requeued == run(request, outcomes)
    assert_received {:requeue, %{"rebuilt" => nil, "replacements" => [], "issues" => issues}}
    assert Enum.map(issues, & &1["commit"]) == commits
    assert Enum.all?(issues, &(&1["kind"] == "conflict"))
  end

  test "unproved stale, malformed plan, thrown Git error and unverifiable CAS hold" do
    assert :hold == invoke(fn -> :hold end, fn _, _ -> flunk() end, fn _, _, _, _ -> flunk() end)
    assert :hold == run(fn _, params -> planned(Map.put(params, "new_base", @base)) end, @outcomes)

    for bad <- [[], [nil], [hd(@changes), hd(@changes)], [%{"id" => "", "commit" => @head}]] do
      assert :hold == run(fn _, params -> planned(params, bad) end, @outcomes)
    end

    assert :hold == invoke(&prove/0, fn _, p -> planned(p) end, fn _, _, _, _ -> throw(:git) end)
    assert :hold == invoke(&prove/0, fn _, p -> planned(p) end, fn _, _, _, _ -> {:error, :unverified} end)

    assert :hold ==
             run(
               fn
                 "progress_rebase_plan", p -> planned(p)
                 "progress_requeue", _ -> :unknown
               end,
               @outcomes
             )

    {:ok, count} = Agent.start_link(fn -> 0 end)
    move_twice = fn -> Agent.get_and_update(count, &{if(&1 == 0, do: {:ok, @new_base}, else: {:ok, @base}), &1 + 1}) end
    assert :hold == invoke(move_twice, fn "progress_rebase_plan", p -> planned(p) end, fn _, _, _, _ -> {:ok, @outcomes} end)
  end

  test "foreign, malformed or incomplete local evidence never reaches CAS" do
    [one, two | _] = @refs

    for bad <- [
          %{@outcomes | rebased: nil},
          %{@outcomes | rebased: [nil]},
          %{@outcomes | rebased: [%{original: @base, commit: @head}]},
          %{@outcomes | conflicts: nil},
          %{@outcomes | conflicts: [nil]},
          %{@outcomes | conflicts: [@base]},
          %{@outcomes | blocked: [%{original: one, prerequisites: [one]}]},
          %{@outcomes | blocked: [%{original: one, prerequisites: [:invalid | :improper]}]},
          %{@outcomes | candidate: nil},
          %{@outcomes | candidate: %{@outcomes.candidate | changesets: [two]}},
          %{@outcomes | conflicts: []},
          %{@outcomes | conflicts: [one, two]}
        ] do
      assert :hold == run(fn "progress_rebase_plan", p -> planned(p) end, bad)
    end
  end

  defp run(request, outcomes) do
    invoke(&prove/0, request, fn _, _, _, _ -> {:ok, outcomes} end)
  end

  defp invoke(proof, request, rebase) do
    OperatorStaleRecovery.recover(@settings, @scope, @candidate, proof, request, rebase)
  end

  defp prove, do: {:ok, @new_base}
  defp planned(params, changes \\ @changes), do: {:ok, Map.merge(params, %{"status" => "planned", "changesets" => changes})}
end
