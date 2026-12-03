defmodule SymphonyElixir.GitHub.OperatorReleaseTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.OperatorRelease
  alias SymphonyElixir.ReleaseMergeJournal

  @moduletag :tmp_dir

  @repo "example/project"
  @target "release/v1.2"
  @required "required-ci"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @merge String.duplicate("d", 40)
  @other String.duplicate("e", 40)
  @pr "/repos/#{@repo}/pulls/17"
  @branch "/repos/#{@repo}/branches/release%2Fv1.2"
  @protection_path @branch <> "/protection"
  @compare "/repos/#{@repo}/compare/#{@base}...#{@head}?per_page=1"
  @head_path "/repos/#{@repo}/git/commits/#{@head}"
  @commit_path "/repos/#{@repo}/git/commits/#{@merge}"
  @merge_path @pr <> "/merge"
  @candidate %{repository: @repo, target: @target, number: 17, base: @base, head: @head, tree: @tree}
  @receipt %{
    candidate: @candidate,
    admission: %{candidate: @candidate, outcome: :passed, evidence: "admitted-ci-run-and-attempt"},
    review: %{candidate: @candidate, outcome: :approved, evidence: "reviewed-exact-candidate"}
  }
  @settings %{repository: @repo, target: @target, required_check: @required, gh_path: "/test/bin/gh", mode: :merge}
  @protection %{
    "enforce_admins" => %{"enabled" => true},
    "allow_force_pushes" => %{"enabled" => false},
    "allow_deletions" => %{"enabled" => false},
    "required_status_checks" => %{"strict" => true, "checks" => [%{"context" => @required, "app_id" => 5}]}
  }

  test "strict preflight precedes the durable claim; merge preserves exactly the validated parents", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {_fixture, config} = fixture(journal)
    assert {:ok, @merge} = OperatorRelease.run(config, @receipt, journal)
    assert_receive {:protection, {:ok, :unclaimed}}
    assert_receive {:put, ["-f", "sha=#{@head}", "-f", "merge_method=merge"], {:ok, :uncertain}}
    assert {:ok, {:confirmed, @merge}} = ReleaseMergeJournal.lookup(journal, intent())
    assert {:ok, @merge} = OperatorRelease.run(config, @receipt, journal)
    refute_received {:put, _, _}
  end

  test "invalid proof, stale preflight and missing strict protection cannot claim a write", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {fixture, config} = fixture(journal)
    bad_review = %{@receipt | review: %{@receipt.review | candidate: %{@candidate | head: @other}}}
    bad_admission = %{@receipt | admission: %{@receipt.admission | evidence: " "}}
    assert {:error, :invalid_operator_release_receipt} = OperatorRelease.run(config, bad_review, journal)
    assert {:error, :invalid_operator_release_receipt} = OperatorRelease.run(config, bad_admission, journal)
    assert {:error, :invalid_operator_release_receipt} = OperatorRelease.run(config, nil, journal)
    assert {:error, :invalid_operator_release_receipt} = OperatorRelease.run(%{config | target: "other"}, @receipt, journal)

    Agent.update(fixture, &Map.put(&1, :protection, %{}))
    assert {:error, :strict_protection_required} = OperatorRelease.run(config, @receipt, journal)
    assert_receive {:protection, {:ok, :unclaimed}}
    Agent.update(fixture, &Map.merge(&1, %{protection: @protection, live_base: @other}))
    assert {:error, :stale_or_unverified_candidate} = OperatorRelease.run(config, @receipt, journal)
    assert_receive {:protection, {:ok, :unclaimed}}
    assert {:ok, :unclaimed} = ReleaseMergeJournal.lookup(journal, intent())
    refute_received {:put, _, _}
  end

  test "an ambiguous restart only reconciles and never writes again", %{tmp_dir: dir} do
    path = Path.join(dir, "merge.dets")
    {:ok, journal} = ReleaseMergeJournal.start_link(path)
    {fixture, config} = fixture(journal, %{on_put: :unknown, dynamic_owner: true})
    assert {:error, :merge_unconfirmed} = OperatorRelease.run(config, @receipt, journal)
    assert_receive {:put, _, {:ok, :uncertain}}
    GenServer.stop(journal)

    journal = start_journal(dir)
    assert {:error, :merge_unconfirmed} = OperatorRelease.run(config, @receipt, journal)
    assert {:ok, :uncertain} = ReleaseMergeJournal.lookup(journal, intent())
    refute_received {:put, _, _}
    Agent.update(fixture, &Map.put(&1, :merged, true))

    assert {:ok, @merge} = OperatorRelease.run(config, @receipt, journal)
    assert {:ok, {:confirmed, @merge}} = ReleaseMergeJournal.lookup(journal, intent())
    refute_received {:put, _, _}
  end

  test "wrong ordered merge parents or changing readback never confirm the journal", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {fixture, config} = fixture(journal, %{final_parents: [@other, @head]})
    assert {:error, :merge_unconfirmed} = OperatorRelease.run(config, @receipt, journal)
    assert_receive {:put, _, {:ok, :uncertain}}
    assert {:ok, :uncertain} = ReleaseMergeJournal.lookup(journal, intent())

    Agent.update(fixture, &Map.merge(&1, %{final_parents: [@base, @head], alter_repeat: true, commit_reads: 0}))
    assert {:error, :invalid_merge_evidence} = OperatorRelease.run(config, @receipt, journal)
    assert {:ok, :uncertain} = ReleaseMergeJournal.lookup(journal, intent())
    refute_received {:put, _, _}
  end

  test "does not write if another owner claimed the same intent during preflight", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {_fixture, config} = fixture(journal, %{claim_during_preflight: true})
    assert {:error, :merge_unconfirmed} = OperatorRelease.run(config, @receipt, journal)
    assert_receive {:protection, {:ok, :unclaimed}}
    assert_receive {:racing_claim, {:ok, :dispatch}}
    assert {:ok, :uncertain} = ReleaseMergeJournal.lookup(journal, intent())
    refute_received {:put, _, _}
  end

  test "does not adopt an externally merged PR without a durable claim", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {_fixture, config} = fixture(journal, %{merged: true})
    assert {:error, :merge_attempt_not_found} = OperatorRelease.run(config, @receipt, journal)
    assert {:ok, :unclaimed} = ReleaseMergeJournal.lookup(journal, intent())
    refute_received {:put, _, _}
  end

  test "an unavailable journal or CLI fails closed", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {_fixture, config} = fixture(journal)
    old = Process.flag(:trap_exit, true)

    try do
      assert {:error, :operator_cli_unavailable} = OperatorRelease.run(%{config | gh_path: "relative"}, @receipt, journal)
      assert {:error, :invalid_operator_release_settings} = OperatorRelease.run(%{}, @receipt, journal)
      assert {:error, :merge_journal_unavailable} = OperatorRelease.run(config, @receipt, :missing_merge_journal)
      assert {:ok, :unclaimed} = ReleaseMergeJournal.lookup(journal, intent())
    after
      Process.flag(:trap_exit, old)
    end
  end

  test "read-only recovery requires exact signed-in readback and the matching durable attempt", %{tmp_dir: dir} do
    journal = start_journal(dir)
    {fixture, config} = fixture(journal, %{merged: true})
    assert {:error, :invalid_operator_release_settings} == OperatorRelease.reconcile(nil, @candidate, journal)
    assert {:error, :invalid_operator_release_receipt} == OperatorRelease.reconcile(config, nil, journal)

    assert {:error, :invalid_operator_release_receipt} ==
             OperatorRelease.reconcile(%{config | mode: :invalid}, @candidate, journal)

    assert {:error, :merge_journal_unavailable} == OperatorRelease.reconcile(config, @candidate, :missing_journal)
    assert {:error, :merge_attempt_not_found} == OperatorRelease.reconcile(config, @candidate, journal)
    assert {:ok, :dispatch} == ReleaseMergeJournal.claim(journal, intent())
    assert {:error, :merge_attempt_conflict} == OperatorRelease.reconcile(config, %{@candidate | tree: @other}, journal)

    Agent.update(fixture, &%{&1 | merged: false})
    assert {:error, :merge_unconfirmed} == OperatorRelease.reconcile(config, @candidate, journal)
    Agent.update(fixture, &%{&1 | merged: true, final_parents: [@other, @head]})
    assert {:error, :invalid_merge_evidence} == OperatorRelease.reconcile(config, @candidate, journal)
    Agent.update(fixture, &%{&1 | final_parents: [@base, @head]})
    assert {:ok, @merge} == OperatorRelease.reconcile(config, @candidate, journal)
    assert {:ok, {:confirmed, @merge}} == ReleaseMergeJournal.lookup(journal, intent())

    Agent.update(fixture, &%{&1 | merged: false})
    assert {:error, :merge_unconfirmed} == OperatorRelease.reconcile(config, @candidate, journal)
    refute_received {:put, _, _}
    refute_received {:protection, _}
  end

  defp start_journal(dir), do: start_supervised!({ReleaseMergeJournal, Path.join(dir, "merge.dets")})
  defp intent, do: Map.put(@candidate, :mode, :merge)

  defp fixture(journal, overrides \\ %{}) do
    default = %{
      merged: false,
      protection: @protection,
      live_base: @base,
      final_parents: [@base, @head],
      commit_reads: 0
    }

    server = start_supervised!({Agent, fn -> Map.merge(default, overrides) end})
    owner = if overrides[:dynamic_owner], do: ReleaseMergeJournal, else: journal
    observer = self()

    runner = fn _executable, args, _ms ->
      [_, method, _, _, _, _, path | fields] = Enum.drop(args, 9)
      response(server, {method, path, fields}, owner, observer)
    end

    {server, Map.put(@settings, :runner, runner)}
  end

  defp response(server, {"GET", @pr, []}, _, _) do
    Agent.get(server, fn state ->
      payload = %{
        "number" => 17,
        "state" => if(state.merged, do: "closed", else: "open"),
        "draft" => false,
        "merged" => state.merged,
        "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
        "head" => %{"sha" => @head, "repo" => %{"full_name" => @repo}},
        "merge_commit_sha" => @merge
      }

      json(payload)
    end)
  end

  defp response(server, {"GET", @protection_path, []}, journal, observer) do
    send(observer, {:protection, ReleaseMergeJournal.lookup(journal, intent())})
    Agent.get(server, &json(&1.protection))
  end

  defp response(server, {"GET", @branch, []}, journal, observer) do
    {base, other_claim?} = Agent.get(server, &{&1.live_base, &1[:claim_during_preflight]})
    if other_claim?, do: send(observer, {:racing_claim, ReleaseMergeJournal.claim(journal, intent())})
    json(%{"name" => @target, "commit" => %{"sha" => base}})
  end

  defp response(_server, {"GET", @head_path, []}, _, _), do: json(commit(@head, [@other], @tree))

  defp response(_server, {"GET", @compare, []}, _, _) do
    json(%{"status" => "ahead", "ahead_by" => 2, "behind_by" => 0, "base_commit" => %{"sha" => @base}, "merge_base_commit" => %{"sha" => @base}})
  end

  defp response(server, {"GET", @commit_path, []}, _, _) do
    Agent.get_and_update(server, fn state ->
      tree = if state[:alter_repeat] == true and state.commit_reads > 0, do: @other, else: @tree
      {json(commit(@merge, state.final_parents, tree)), %{state | commit_reads: state.commit_reads + 1}}
    end)
  end

  defp response(server, {"PUT", @merge_path, fields}, journal, observer) do
    send(observer, {:put, fields, ReleaseMergeJournal.lookup(journal, intent())})

    Agent.get_and_update(server, fn state ->
      if state[:on_put] == :unknown do
        {{:error, :timeout}, state}
      else
        {json(%{"merged" => true}), %{state | merged: true}}
      end
    end)
  end

  defp commit(sha, parents, tree), do: %{"sha" => sha, "tree" => %{"sha" => tree}, "parents" => Enum.map(parents, &%{"sha" => &1})}
  defp json(value), do: {:ok, Jason.encode!(value)}
end
