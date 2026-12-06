defmodule SymphonyElixir.GitHub.OperatorMarkReadyTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.OperatorMarkReady

  @owner "example"
  @name "project"
  @repo "#{@owner}/#{@name}"
  @target "delivery/integration"
  @namespace "ops/batches"
  @actor 42
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @other String.duplicate("d", 40)
  @node "PR_valid_123"
  @candidate %{repository: @repo, target: @target, base: @base, head: @head, tree: @tree, number: 7}
  @settings %{repository: @repo, target: @target, candidate_namespace: @namespace, actor_id: @actor}
  @pull %{
    "id" => @node,
    "number" => 7,
    "state" => "OPEN",
    "isDraft" => true,
    "baseRefName" => @target,
    "baseRefOid" => @base,
    "headRefName" => "#{@namespace}/#{@head}",
    "headRefOid" => @head,
    "author" => %{"databaseId" => @actor},
    "headRepository" => %{"nameWithOwner" => @repo}
  }

  test "writes exactly once and requires a fresh authoritative read after a timeout" do
    adapters = adapters([obs(:draft), obs(:draft), obs(:ready)], graph(@pull), fn -> exit(:timeout) end)
    assert {:ok, :ready} = run(adapters)
    assert_received {:read, @candidate}
    assert_received {:query, %{"owner" => @owner, "name" => @name, "number" => 7}}
    assert_received {:read, @candidate}
    assert_received {:mutation, %{"id" => @node}}
    assert_received {:read, @candidate}
    refute_received {:mutation, _}
  end

  test "an acknowledged mutation is not evidence when readback is stale, missing, or still draft" do
    for {readback, error} <- [{obs(:draft), :unknown}, {:unknown, :unknown}, {obs(:ready, @other), :stale_candidate}] do
      adapters = adapters([obs(:draft), obs(:draft), readback])
      assert {:error, ^error} = run(adapters)
      assert_received {:mutation, %{"id" => @node}}
      refute_received {:mutation, _}
    end
  end

  test "already-ready or stale observation never writes; identity must match before mutation" do
    assert {:ok, :ready} = run(adapters([obs(:ready)]))
    assert {:error, :stale_candidate} = run(adapters([obs(:draft, @other)]))
    assert {:error, :unknown} = run(adapters([obs(:merged)]))
    assert {:error, :stale_candidate} = run(adapters([obs(:draft), obs(:draft, @other)]))
    assert {:error, :unknown} = run(adapters([obs(:draft)], graph(%{@pull | "id" => "bad id"})))
    assert {:error, :unknown} = run(adapters([obs(:draft)], graph(%{@pull | "headRefOid" => @other})))
    assert {:error, :unknown} = run(adapters([obs(:draft)], graph(%{@pull | "author" => %{"databaseId" => 24}})))
    assert {:error, :unknown} = run(adapters([obs(:draft)], Map.put(graph(@pull), "errors", [%{}])))
    assert {:error, :unknown} = run(%{adapters([]) | read: fn _ -> throw(:unavailable) end})
    refute_received {:mutation, _}
  end

  test "invalid forms do not invoke any callback" do
    invalid = {:error, :invalid_mark_ready_request}
    assert invalid == run(nil)
    assert invalid == OperatorMarkReady.dispatch(@settings, @candidate, %{read: fn _ -> flunk() end})
    assert invalid == OperatorMarkReady.run(@settings, %{@candidate | number: 0}, adapters([]))
    assert invalid == OperatorMarkReady.run(%{@settings | candidate_namespace: @target}, @candidate, adapters([]))
    refute_received {:query, _}
    refute_received {:read, _}
  end

  defp run(adapters), do: OperatorMarkReady.run(@settings, @candidate, adapters)

  defp obs(state, base \\ @base), do: {:ok, %{candidate: @candidate, state: state, current_base: base}}

  defp graph(data), do: %{"data" => %{"repository" => %{"nameWithOwner" => @repo, "pullRequest" => data}}}

  defp adapters(obs, query \\ graph(@pull), mutate \\ fn -> {:ok, %{}} end) do
    {:ok, agent} = Agent.start_link(fn -> obs end)

    %{
      read: fn @candidate ->
        send(self(), {:read, @candidate})
        Agent.get_and_update(agent, fn [head | tail] -> {head, tail} end)
      end,
      graphql: fn
        "query SymphonyDraftIdentity" <> _, args ->
          send(self(), {:query, args})
          {:ok, query}

        "mutation SymphonyMarkExactDraftReady" <> _ = doc, args ->
          assert doc =~ "markPullRequestReadyForReview(input: {pullRequestId: $id})"
          send(self(), {:mutation, args})
          mutate.()
      end
    }
  end
end
