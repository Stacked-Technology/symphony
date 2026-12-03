defmodule SymphonyElixir.GitHub.PendingBatchPrTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.{PendingBatchPr, ReleasePublisher}

  @moduletag :tmp_dir

  @repo "example/project"
  @target "release/v1.2"
  @namespace "batch/candidates"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @new_target String.duplicate("d", 40)
  @actor 42
  @snapshot %{repository: @repo, target: @target, base: @base, head: @head, tree: @tree}
  @branch "#{@namespace}/#{@head}"
  @pulls "/repos/#{@repo}/pulls"
  @prefix "/repos/#{@repo}/"
  @base_path @prefix <> "branches/release%2Fv1.2"
  @head_path @prefix <> "branches/batch%2Fcandidates%2F#{@head}"
  @commit_path @prefix <> "git/commits/#{@head}"
  @compare_path @prefix <> "compare/#{@base}...#{@head}?per_page=1"
  @parents [%{"sha" => @tree}, %{"sha" => @new_target}]
  @ahead %{
    "status" => "ahead",
    "ahead_by" => 4,
    "behind_by" => 0,
    "base_commit" => %{"sha" => @base},
    "merge_base_commit" => %{"sha" => @base}
  }

  test "one draft write survives a lost response and closing the client's process", %{tmp_dir: dir} do
    {fixture, opts} = fixture(dir, %{post_reply: {:error, :timeout}, hide_after_post: true})
    {:ok, client} = PendingBatchPr.start_link(opts)
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    assert_receive {:post, request}
    refute_received :compare
    assert request["draft"] and not request["maintainer_can_modify"]
    assert request["base"] == @target and request["head"] == @branch
    assert request["body"] =~ ~r/<!-- symphony-pending-batch:[0-9a-f]{64} -->/

    Agent.update(fixture, &Map.put(&1, :hide, false))
    GenServer.stop(client)
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    client = start_supervised!({PendingBatchPr, opts})
    exact = %{number: 117, url: "https://github.com/#{@repo}/pull/117", draft: true, target_head: @base, status: :awaiting_admission}
    assert {:ok, ^exact} = PendingBatchPr.open(client, @snapshot)
    assert {:ok, ^exact} = PendingBatchPr.open(client, @snapshot)
    refute_received {:post, _}
  end

  test "a merge or target movement cannot be mistaken for an admitted draft", %{tmp_dir: dir} do
    {fixture, opts} = fixture(dir, %{move_on_post: true})
    client = start_supervised!({PendingBatchPr, opts})
    assert {:ok, %{status: :stale_target, target_head: @new_target, draft: true}} = PendingBatchPr.open(client, @snapshot)
    assert_receive {:post, _}

    Agent.update(fixture, fn state ->
      pr = %{hd(state.prs) | "state" => "closed", "draft" => false}
      %{state | prs: [pr]}
    end)

    assert {:ok, %{status: :closed, draft: false}} = PendingBatchPr.open(client, @snapshot)
    refute_received {:post, _}
  end

  test "known stale target and wrong candidate evidence prevent writes", %{tmp_dir: dir} do
    {fixture, opts} = fixture(dir, %{target_sha: @new_target})
    client = start_supervised!({PendingBatchPr, opts})
    assert {:error, :stale_target} = PendingBatchPr.open(client, @snapshot)
    Agent.update(fixture, &Map.merge(&1, %{target_sha: @base, candidate_sha: @new_target}))
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    Agent.update(fixture, &Map.merge(&1, %{candidate_sha: @head, commit_tree: @new_target}))
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    Agent.update(fixture, &Map.merge(&1, %{commit_tree: @tree, broken_branch: true}))
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    assert {:error, :rejected} = PendingBatchPr.open(client, %{@snapshot | target: "main"})
    refute_received {:post, _}
  end

  test "opens an attributed multi-parent draft only against its exact proven ancestor", %{tmp_dir: dir} do
    {fixture, opts} = fixture(dir, %{parents: @parents})
    client = start_supervised!({PendingBatchPr, opts})
    assert {:ok, %{status: :awaiting_admission}} = PendingBatchPr.open(client, @snapshot)
    assert_receive :compare
    assert_receive {:post, _}
    assert {:ok, %{status: :awaiting_admission}} = PendingBatchPr.open(client, @snapshot)
    refute_received :compare
    refute_received {:post, _}

    Agent.update(fixture, &Map.put(&1, :candidate_sha, @new_target))
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    refute_received {:post, _}
  end

  test "holds bad comparison or malformed parents and does not claim a moved snapshot", %{tmp_dir: dir} do
    {fixture, opts} = fixture(dir, %{parents: @parents})
    client = start_supervised!({PendingBatchPr, opts})

    for compare <- [
          %{@ahead | "merge_base_commit" => %{"sha" => @new_target}},
          %{@ahead | "base_commit" => %{"sha" => @new_target}},
          %{@ahead | "behind_by" => 1},
          %{@ahead | "ahead_by" => 0},
          %{@ahead | "status" => "diverged"}
        ] do
      Agent.update(fixture, &Map.put(&1, :compare, compare))
      assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
      assert_receive :compare
    end

    for parents <- [[], [%{"sha" => @tree}], [%{"sha" => @tree}, %{}], [%{"sha" => @head} | @parents]] do
      Agent.update(fixture, &Map.put(&1, :parents, parents))
      assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
      refute_received :compare
    end

    Agent.update(fixture, &Map.merge(&1, %{parents: @parents, compare: @ahead, move_candidate_on_compare: true}))
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    assert_receive :compare
    refute_received {:post, _}

    Agent.update(fixture, fn state ->
      %{state | candidate_sha: @head}
      |> Map.merge(%{move_candidate_on_compare: false, move_target_on_compare: true})
    end)

    assert {:error, :stale_target} = PendingBatchPr.open(client, @snapshot)
    assert_receive :compare
    refute_received {:post, _}

    Agent.update(fixture, &Map.merge(&1, %{target_sha: @base, move_target_on_compare: false}))
    assert {:ok, %{status: :awaiting_admission}} = PendingBatchPr.open(client, @snapshot)
    assert_receive {:post, _}
    refute_received {:post, _}
  end

  test "never retries an uncertain write that did not appear, or accepts a different intent", %{tmp_dir: dir} do
    {_fixture, opts} = fixture(dir, %{post_reply: {:error, :timeout}, invisible_write: true})
    client = start_supervised!({PendingBatchPr, opts})
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    assert_receive {:post, _}
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    assert {:error, :unknown} = PendingBatchPr.open(client, %{@snapshot | tree: @new_target})
    refute_received {:post, _}
  end

  test "won't reuse a mismatched, ambiguous, truncated or unauthenticated PR", %{tmp_dir: dir} do
    {fixture, opts} = fixture(dir, %{})
    client = start_supervised!({PendingBatchPr, opts})
    assert {:ok, %{status: :awaiting_admission}} = PendingBatchPr.open(client, @snapshot)
    assert_receive {:post, _}
    pr = Agent.get(fixture, &hd(&1.prs))
    wrong_repo = put_in(pr, ["head", "repo", "full_name"], "other/project")
    wrong_actor = put_in(pr, ["user", "id"], 123)

    for invalid <- [[pr, pr], [wrong_repo], [wrong_actor], [%{pr | "body" => "spoof"}], List.duplicate(pr, 100)] do
      Agent.update(fixture, &Map.put(&1, :prs, invalid))
      assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    end

    Agent.update(fixture, &Map.merge(&1, %{prs: [pr], broken_branch: true}))
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
    refute_received {:post, _}
  end

  test "invalid settings do not open a journal", %{tmp_dir: dir} do
    {_fixture, opts} = fixture(dir, %{})

    for override <- [[target: @namespace <> "/other"], [actor_id: 0], [journal: "relative"], [repository: "../bad"]] do
      assert {:stop, :invalid_pending_batch_pr_options} = PendingBatchPr.init(Keyword.merge(opts, override))
    end
  end

  test "a transport exception does not create a candidate", %{tmp_dir: dir} do
    {_fixture, opts} = fixture(dir, %{})
    request = fn _, _, _ -> raise "network failure" end
    client = start_supervised!({PendingBatchPr, Keyword.put(opts, :request, request)})
    assert {:error, :unknown} = PendingBatchPr.open(client, @snapshot)
  end

  defp fixture(dir, overrides) do
    initial = %{target_sha: @base, candidate_sha: @head, commit_tree: @tree, prs: [], hide: false}
    fixture = start_supervised!({Agent, fn -> Map.merge(initial, overrides) end})
    observer = self()
    query = @pulls <> "?" <> ReleasePublisher.pulls_query(@repo, @branch, @target)

    request = fn
      :get, ^query, nil ->
        Agent.get(fixture, fn state -> {:ok, if(state.hide, do: [], else: state.prs)} end)

      :get, @base_path, nil ->
        Agent.get(fixture, &branch_response(&1, @target, :target_sha))

      :get, @head_path, nil ->
        Agent.get(fixture, &branch_response(&1, @branch, :candidate_sha))

      :get, @commit_path, nil ->
        Agent.get(fixture, &commit_response/1)

      :get, @compare_path, nil ->
        send(observer, :compare)
        Agent.get_and_update(fixture, &compare_response/1)

      :post, @pulls, body ->
        send(observer, {:post, body})
        Agent.get_and_update(fixture, &store_post(&1, body))
    end

    {fixture, [repository: @repo, target: @target, candidate_namespace: @namespace, actor_id: @actor, journal: Path.join(dir, "pending.dets"), request: request]}
  end

  defp commit_response(state) do
    parents = Map.get(state, :parents, [%{"sha" => @base}])
    {:ok, %{"sha" => @head, "tree" => %{"sha" => state.commit_tree}, "parents" => parents}}
  end

  defp compare_response(state) do
    next = %{
      state
      | candidate_sha: if(state[:move_candidate_on_compare], do: @new_target, else: state.candidate_sha),
        target_sha: if(state[:move_target_on_compare], do: @new_target, else: state.target_sha)
    }

    {{:ok, Map.get(state, :compare, @ahead)}, next}
  end

  defp branch_response(state, branch, key) do
    if Map.get(state, :broken_branch),
      do: {:error, :unknown},
      else: {:ok, %{"name" => branch, "commit" => %{"sha" => Map.fetch!(state, key)}}}
  end

  defp store_post(state, body) do
    pr = %{
      "number" => 117,
      "state" => "open",
      "draft" => true,
      "body" => body["body"],
      "user" => %{"id" => @actor},
      "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
      "head" => %{"ref" => @branch, "sha" => @head, "repo" => %{"full_name" => @repo}}
    }

    next =
      Map.merge(state, %{
        prs: if(state[:invisible_write], do: [], else: [pr]),
        hide: !!state[:hide_after_post],
        target_sha: if(state[:move_on_post], do: @new_target, else: state.target_sha)
      })

    {Map.get(state, :post_reply, {:ok, pr}), next}
  end
end
