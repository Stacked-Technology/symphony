defmodule SymphonyElixir.GitHub.CheckedMergeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CheckedMerge

  @scope "/repos/example/project"
  @pr "#{@scope}/pulls/17"
  @merge_path @pr <> "/merge"
  @branch "#{@scope}/branches/release%2Fv1.2"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @merged String.duplicate("d", 40)
  @options %{repository: "example/project", target: "release/v1.2", required_check: "required-ci"}
  @receipt Map.merge(Map.take(@options, [:repository, :target]), %{
             number: 17,
             base: @base,
             head: @head,
             tree: @tree,
             outcome: :passed,
             reviewed: true
           })
  @open_pr %{
    "state" => "open",
    "draft" => false,
    "base" => %{"repo" => %{"full_name" => "example/project"}, "ref" => "release/v1.2", "sha" => @base},
    "head" => %{"repo" => %{"full_name" => "example/project"}, "sha" => @head}
  }
  @protection %{
    "enforce_admins" => %{"enabled" => true},
    "allow_force_pushes" => %{"enabled" => false},
    "allow_deletions" => %{"enabled" => false},
    "required_status_checks" => %{"strict" => true, "checks" => [%{"context" => "required-ci", "app_id" => 5}]}
  }
  @candidate %{"sha" => @head, "parents" => [%{"sha" => @base}], "tree" => %{"sha" => @tree}}
  @result_commit Map.put(@candidate, "sha", @merged)

  test "uses one head-pinned merge and reconciles an uncertain response" do
    request = transport(self(), %{merge_reply: {:error, :timeout}})
    assert {:ok, @merged} = CheckedMerge.run(@options, @receipt, request)
    assert_receive {:write, @merge_path, %{"sha" => @head, "merge_method" => "squash"}}
    refute_received {:write, _, _}
  end

  test "does not merge after base drift or branch protection loss" do
    request = transport(self(), %{base: @merged})
    assert {:error, :stale_or_unverified_candidate} = CheckedMerge.run(@options, @receipt, request)
    request = transport(self(), %{protection: {:error, :not_found}})
    assert {:error, :strict_protection_required} = CheckedMerge.run(@options, @receipt, request)
    refute_received {:write, _, _}
  end

  test "requires protection for the configured CI check and an exact receipt and target" do
    request = transport(self(), %{})

    assert {:error, :strict_protection_required} =
             CheckedMerge.run(%{@options | required_check: "other"}, @receipt, request)

    assert {:error, :invalid_merge_scope_or_receipt} = CheckedMerge.run(@options, %{@receipt | target: "main"}, request)
    assert {:error, :invalid_merge_scope_or_receipt} = CheckedMerge.run(@options, %{@receipt | reviewed: false}, request)
    assert {:error, :invalid_merge_scope_or_receipt} = CheckedMerge.run(nil, nil, nil)
    refute_received {:write, _, _}
  end

  test "surfaces a refusal or mismatched merged tree instead of reporting completion" do
    request = transport(self(), %{merge_reply: {:ok, %{"merged" => false}}, merged: false})
    assert {:error, :merge_refused} = CheckedMerge.run(@options, @receipt, request)

    request = transport(self(), %{result_tree: @head})
    assert {:error, :merge_unconfirmed} = CheckedMerge.run(@options, @receipt, request)
  end

  test "a restarted coordinator verifies the recorded merge without attempting a second write" do
    prior = Map.merge(@open_pr, %{"state" => "closed", "merged" => true, "merge_commit_sha" => @merged})
    request = transport(self(), %{initial: prior})
    assert {:ok, @merged} = CheckedMerge.run(@options, @receipt, request)

    request = transport(self(), %{initial: prior, result_tree: @base})
    assert {:error, :merge_unconfirmed} = CheckedMerge.run(@options, @receipt, request)

    request = transport(self(), %{initial: Map.put(prior, "merged", false)})
    assert {:error, :stale_or_unverified_candidate} = CheckedMerge.run(@options, @receipt, request)
    refute_received {:write, _, _}
  end

  defp transport(test, opts) do
    seen = :atomics.new(1, [])

    fn
      :get, @pr, nil ->
        if :atomics.get(seen, 1) == 0, do: {:ok, Map.get(opts, :initial, @open_pr)}, else: {:ok, %{"merged" => Map.get(opts, :merged, true), "merge_commit_sha" => @merged}}

      :get, @scope <> "/git/commits/" <> @head, nil ->
        {:ok, @candidate}

      :get, @scope <> "/git/commits/" <> @merged, nil ->
        {:ok, Map.put(@result_commit, "tree", %{"sha" => Map.get(opts, :result_tree, @tree)})}

      :get, @branch <> "/protection", nil ->
        Map.get(opts, :protection, {:ok, @protection})

      :get, @branch, nil ->
        {:ok, %{"name" => "release/v1.2", "commit" => %{"sha" => Map.get(opts, :base, @base)}}}

      :put, endpoint, body ->
        send(test, {:write, endpoint, body})
        :atomics.add(seen, 1, 1)
        Map.get(opts, :merge_reply, {:ok, %{"merged" => true}})
    end
  end
end
