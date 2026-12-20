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
  @other_parent String.duplicate("e", 40)
  @compare "#{@scope}/compare/#{@base}...#{@head}?per_page=1"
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
    "number" => 17,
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
  @compare_evidence %{
    "status" => "ahead",
    "ahead_by" => 3,
    "behind_by" => 0,
    "base_commit" => %{"sha" => @base},
    "merge_base_commit" => %{"sha" => @base}
  }
  @ordered_parents [%{"sha" => @base}, %{"sha" => @head}]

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

  test "requires both pinned apps from the effective current branch rules" do
    checks = [%{"context" => "required-ci", "integration_id" => 5}, %{"context" => "scope", "integration_id" => 5}]

    parameters = %{
      "strict_required_status_checks_policy" => true,
      "do_not_enforce_on_create" => false,
      "required_status_checks" => checks
    }

    rule = %{"type" => "required_status_checks", "parameters" => parameters}
    direct = {:ok, %{@protection | "required_status_checks" => nil}}
    opts = Map.put(@options, :required_check_integrations, %{"required-ci" => 5, "scope" => 5})

    assert {:ok, @merged} = CheckedMerge.run(opts, @receipt, transport(self(), %{protection: direct, rules: {:ok, [rule]}}))
    assert_receive {:write, @merge_path, _}

    assert {:error, :strict_protection_required} =
             CheckedMerge.run(@options, @receipt, transport(self(), %{protection: direct, rules: {:ok, [rule]}}))

    wrong_checks = List.replace_at(checks, 1, %{"context" => "scope", "integration_id" => 6})

    wrong = %{
      "strict_required_status_checks_policy" => false,
      "do_not_enforce_on_create" => true,
      "required_status_checks" => wrong_checks
    }

    for {key, value} <- wrong do
      rejected = %{rule | "parameters" => Map.put(parameters, key, value)}

      assert {:error, :strict_protection_required} =
               CheckedMerge.run(opts, @receipt, transport(self(), %{protection: direct, rules: {:ok, [rejected]}}))
    end

    for bad_rules <- [{:error, :not_found}, {:ok, []}, {:ok, [rule, rule]}] do
      assert {:error, :strict_protection_required} =
               CheckedMerge.run(opts, @receipt, transport(self(), %{protection: direct, rules: bad_rules}))
    end

    refute_received {:write, _, _}
  end

  test "rejects malformed app configuration and unsupported direct protection without falling back" do
    malformed = Map.put(@options, :required_check_integrations, [{"required-ci", 5}])
    assert {:error, :strict_protection_required} = CheckedMerge.run(malformed, @receipt, transport(self(), %{}))

    direct = @protection["required_status_checks"]

    checks =
      Enum.map(direct["checks"], fn %{"context" => name, "app_id" => id} ->
        %{"context" => name, "integration_id" => id}
      end)

    rules =
      {:ok,
       [
         %{
           "type" => "required_status_checks",
           "parameters" => %{
             "strict_required_status_checks_policy" => true,
             "do_not_enforce_on_create" => false,
             "required_status_checks" => checks
           }
         }
       ]}

    opts = Map.put(@options, :required_check_integrations, %{"required-ci" => 5})

    for configuration <- [%{direct | "strict" => false}, %{direct | "checks" => %{"required-ci" => 5}}] do
      protection = {:ok, %{@protection | "required_status_checks" => configuration}}
      request = transport(self(), %{protection: protection, rules: rules})
      assert {:error, :strict_protection_required} = CheckedMerge.run(opts, @receipt, request)
    end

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

  test "merge mode preserves a multi-parent candidate after verifying exact ancestry" do
    request =
      transport(self(), %{
        candidate_parents: [%{"sha" => @other_parent}, %{"sha" => @base}],
        result_parents: @ordered_parents
      })

    assert {:ok, @merged} = CheckedMerge.run(Map.put(@options, :mode, :merge), @receipt, request)
    assert_receive {:write, @merge_path, %{"sha" => @head, "merge_method" => "merge"}}
    refute_received {:write, _, _}
  end

  test "merge mode rejects unknown or mismatched ancestry before writing" do
    for compare <- [
          {:error, :unknown},
          {:ok, %{@compare_evidence | "merge_base_commit" => %{"sha" => @other_parent}}},
          {:ok, %{@compare_evidence | "status" => "diverged"}},
          {:ok, %{@compare_evidence | "behind_by" => 1}},
          {:ok, %{@compare_evidence | "ahead_by" => 0}}
        ] do
      request = transport(self(), %{compare: compare})

      assert {:error, :stale_or_unverified_candidate} =
               CheckedMerge.run(Map.put(@options, :mode, :merge), @receipt, request)
    end

    request = transport(self(), %{candidate_parents: []})

    assert {:error, :stale_or_unverified_candidate} =
             CheckedMerge.run(Map.put(@options, :mode, :merge), @receipt, request)

    request = transport(self(), %{})

    assert {:error, :invalid_merge_scope_or_receipt} =
             CheckedMerge.run(Map.put(@options, :mode, :rebase), @receipt, request)

    refute_received {:write, _, _}
  end

  test "merge mode refuses to confirm the wrong parent order during restart readback" do
    settings = Map.put(@options, :mode, :merge)
    prior = Map.merge(@open_pr, %{"state" => "closed", "merged" => true, "merge_commit_sha" => @merged})
    request = transport(self(), %{initial: prior, result_parents: @ordered_parents})
    assert {:ok, @merged} = CheckedMerge.run(settings, @receipt, request)

    for parents <- [[%{"sha" => @base}], Enum.reverse(@ordered_parents), [%{"sha" => @other_parent}, %{"sha" => @head}]] do
      request = transport(self(), %{initial: prior, result_parents: parents})
      assert {:error, :merge_unconfirmed} = CheckedMerge.run(settings, @receipt, request)
    end

    refute_received {:write, _, _}
  end

  test "does not confirm a post-write result from a differently scoped PR" do
    other = put_in(@open_pr, ["base", "ref"], "main")
    request = transport(self(), %{result_pr: other})
    assert {:error, :merge_unconfirmed} = CheckedMerge.run(@options, @receipt, request)
    assert_receive {:write, @merge_path, _}
  end

  defp transport(test, opts) do
    seen = :atomics.new(1, [])

    fn
      :get, @pr, nil ->
        if :atomics.get(seen, 1) == 0 do
          {:ok, Map.get(opts, :initial, @open_pr)}
        else
          metadata = %{"state" => "closed", "merged" => Map.get(opts, :merged, true), "merge_commit_sha" => @merged}
          {:ok, Map.merge(Map.get(opts, :result_pr, @open_pr), metadata)}
        end

      :get, @compare, nil ->
        Map.get(opts, :compare, {:ok, @compare_evidence})

      :get, @scope <> "/git/commits/" <> @head, nil ->
        {:ok, Map.put(@candidate, "parents", Map.get(opts, :candidate_parents, @candidate["parents"]))}

      :get, @scope <> "/git/commits/" <> @merged, nil ->
        metadata = %{
          "tree" => %{"sha" => Map.get(opts, :result_tree, @tree)},
          "parents" => Map.get(opts, :result_parents, @result_commit["parents"])
        }

        {:ok, Map.merge(@result_commit, metadata)}

      :get, @branch <> "/protection", nil ->
        Map.get(opts, :protection, {:ok, @protection})

      :get, @scope <> "/rules/branches/release%2Fv1.2", nil ->
        Map.get(opts, :rules, {:error, :not_found})

      :get, @branch, nil ->
        {:ok, %{"name" => "release/v1.2", "commit" => %{"sha" => Map.get(opts, :base, @base)}}}

      :put, endpoint, body ->
        send(test, {:write, endpoint, body})
        :atomics.add(seen, 1, 1)
        Map.get(opts, :merge_reply, {:ok, %{"merged" => true}})
    end
  end
end
