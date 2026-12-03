defmodule SymphonyElixir.GitHub.OperatorBatchProgressTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.OperatorBatchProgress
  alias SymphonyElixir.ReleaseMergeJournal

  @moduletag :tmp_dir
  @repo "example/project"
  @target "release/integration"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @other String.duplicate("e", 40)
  @candidate %{repository: @repo, target: @target, number: 17, base: @base, head: @head, tree: @tree}
  @settings %{repository: @repo, target: @target, required_check: "required", gh_path: "/test/bin/gh", mode: :merge}

  setup do
    state = %{phase: :draft, base: @base, admission: :not_requested, review: :pending, claims: MapSet.new(), allow: true}
    agent = start_supervised!({Agent, fn -> state end})
    receiver = self()

    adapters = %{
      read: fn @candidate -> Agent.get(agent, &{:ok, %{candidate: @candidate, state: &1.phase, current_base: &1.base}}) end,
      policy: fn action, @candidate, _ ->
        send(receiver, {:policy, action})
        if Agent.get(agent, & &1.allow), do: :allow, else: :deny
      end,
      claim: fn action, @candidate -> Agent.get_and_update(agent, &claim(&1, action)) end,
      mark_ready: fn @candidate ->
        send(receiver, :mark_ready)
        :unknown
      end,
      request_admission: fn @candidate ->
        send(receiver, :request_admission)
        :unknown
      end,
      admission: fn @candidate -> Agent.get(agent, & &1.admission) end,
      review: fn @candidate -> Agent.get(agent, & &1.review) end
    }

    %{agent: agent, adapters: adapters}
  end

  test "mark-ready and admission are separate, each ambiguous action is attempted once", %{agent: agent, adapters: adapters} do
    assert {:hold, :readiness_unconfirmed} = tick(adapters)
    assert_received :mark_ready
    assert {:hold, :readiness_not_authorized_or_claimed} = tick(adapters)
    refute_received :mark_ready
    refute_received :request_admission
    Agent.update(agent, &%{&1 | phase: :ready})
    assert {:hold, :admission_unverified} = tick(adapters)
    assert_received :request_admission
    assert {:hold, :admission_request_not_authorized_or_claimed} = tick(adapters)
    refute_received :request_admission
    refute_received {:policy, :merge}
  end

  test "bad form, stale base, mismatched PR and policy denial perform no actions", %{agent: agent, adapters: adapters} do
    assert {:error, :invalid_batch_progress_request} = tick(adapters, %{@settings | gh_path: "relative"})
    assert {:error, :invalid_batch_progress_request} = OperatorBatchProgress.tick(@settings, %{@candidate | head: "bad"}, nil, adapters)
    Agent.update(agent, &%{&1 | base: @other})
    assert {:hold, :stale_candidate} = tick(adapters)

    wrong =
      put_in(adapters.read, fn _ ->
        {:ok, %{candidate: %{@candidate | number: 99}, state: :draft, current_base: @base}}
      end)

    assert {:hold, :candidate_unverified} = tick(wrong)
    refute_received {:policy, _}
    Agent.update(agent, &%{&1 | base: @base, allow: false})
    assert {:hold, :readiness_not_authorized_or_claimed} = tick(adapters)
    assert_received {:policy, :mark_ready}
    refute_received :mark_ready
    assert Agent.get(agent, & &1.claims) == MapSet.new()
  end

  test "only exact admitted and approved candidate enters existing checked release", %{
    agent: agent,
    adapters: adapters,
    tmp_dir: dir
  } do
    {:ok, journal} = ReleaseMergeJournal.start_link(Path.join(dir, "release.dets"))
    receiver = self()

    config =
      Map.put(@settings, :runner, fn _, args, _ ->
        send(receiver, {:gh, Enum.at(args, 10)})
        {:error, :unknown}
      end)

    Agent.update(agent, &%{&1 | phase: :ready, admission: evidence(:passed, %{@candidate | tree: @other})})
    assert {:hold, :admission_unverified} = tick(adapters, config, journal)
    Agent.update(agent, &%{&1 | admission: evidence(:passed), review: evidence(:approved, %{@candidate | base: @other})})
    assert {:hold, :review_unverified_or_merge_not_authorized} = tick(adapters, config, journal)
    refute_received {:gh, _}
    Agent.update(agent, &%{&1 | review: evidence(:approved)})
    assert {:hold, :stale_or_unverified_candidate} = tick(adapters, config, journal)
    assert_received {:gh, "GET"}
    refute_received {:gh, "PUT"}
    Agent.update(agent, &%{&1 | phase: :merged})
    assert {:hold, :merge_attempt_not_found} = tick(adapters, config, journal)
    refute_received {:gh, _}
  end

  test "readiness returns only observed current ready, including races", %{adapters: adapters} do
    adapters = %{adapters | claim: fn :mark_ready, @candidate -> :dispatch end}
    draft = observation(:draft)
    ready = observation(:ready)
    stale = observation(:ready, @other)

    for {sequence, expected, wrote} <- [
          {[draft, draft, ready], {:ok, :ready}, true},
          {[draft, draft, stale], {:hold, :stale_candidate}, true},
          {[draft, stale], {:hold, :stale_candidate}, false},
          {[draft, ready], {:ok, :ready}, false}
        ] do
      assert expected == tick(with_reads(adapters, sequence))

      if wrote do
        assert_received :mark_ready
      else
        refute_received :mark_ready
      end
    end
  end

  test "admission rechecks base before requesting, and thrown uncertainty holds", %{adapters: adapters} do
    assert {:hold, :stale_candidate} ==
             tick(with_reads(adapters, [observation(:ready), observation(:ready, @other)]))

    refute_received :request_admission
    assert {:hold, :observation_or_write_uncertain} == tick(%{adapters | read: fn _ -> throw(:offline) end})
  end

  test "invalid settings and shapes do not even read", %{adapters: adapters} do
    broken = %{adapters | read: fn _ -> flunk("must not read invalid request") end}
    invalid = {:error, :invalid_batch_progress_request}
    assert invalid == tick(nil)
    assert invalid == tick(broken, %{})
    assert invalid == OperatorBatchProgress.tick(@settings, %{@candidate | number: 0}, nil, broken)

    invalid_repo = "other repo"

    assert invalid ==
             OperatorBatchProgress.tick(
               %{@settings | repository: invalid_repo},
               %{@candidate | repository: invalid_repo},
               nil,
               broken
             )
  end

  test "an uncertain merged attempt reconciles exact proof and never writes on later ticks", %{
    agent: agent,
    adapters: adapters,
    tmp_dir: dir
  } do
    path = Path.join(dir, "release.dets")
    {:ok, journal} = ReleaseMergeJournal.start_link(path)
    assert {:ok, :dispatch} = ReleaseMergeJournal.claim(journal, Map.put(@candidate, :mode, :merge))
    GenServer.stop(journal)
    {:ok, journal} = ReleaseMergeJournal.start_link(path)
    Agent.update(agent, &%{&1 | phase: :merged, base: @other})
    no_reapproval = fn _ -> flunk("reconciliation must not request current review or admission") end
    read_only = %{adapters | admission: no_reapproval, review: no_reapproval, policy: fn _, _, _ -> flunk() end}
    owner = self()

    runner = fn _, args, _ ->
      method = Enum.at(args, 10)
      send(owner, {:github, method})

      case {method, List.last(args)} do
        {"GET", "/repos/" <> @repo <> "/pulls/17"} ->
          json(merged_pr())

        {"GET", "/repos/" <> @repo <> "/git/commits/" <> @other} ->
          json(%{"tree" => %{"sha" => @tree}, "sha" => @other, "parents" => [%{"sha" => @base}, %{"sha" => @head}]})

        _ ->
          {:error, :unknown}
      end
    end

    config = Map.put(@settings, :runner, runner)
    assert {:ok, {:merged, @other}} = tick(read_only, config, journal)
    assert {:ok, {:merged, @other}} = tick(read_only, config, journal)
    Agent.update(agent, &%{&1 | admission: evidence(:passed), review: evidence(:approved)})
    stale = with_reads(adapters, [observation(:ready), observation(:ready, @other)])
    assert {:hold, :stale_candidate} = tick(stale, config, journal)
    racing = with_reads(adapters, [observation(:ready), observation(:merged, @other)])
    assert {:ok, {:merged, @other}} = tick(racing, config, journal)
    refute_received {:github, "PUT"}
  end

  test "stale recovery requires two exact open reads and a never-dispatched merge slot", %{tmp_dir: dir, adapters: adapters} do
    {:ok, journal} = ReleaseMergeJournal.start_link(Path.join(dir, "release.dets"))
    moved = observation(:draft, @other)
    stale = fn a -> OperatorBatchProgress.stale_base(@settings, @candidate, journal, a) end
    reads = fn expected -> stale.(with_reads(adapters, expected)) end
    assert {:ok, @other} == reads.([moved, moved])
    assert :hold == reads.([moved, :unknown])
    assert :hold == reads.([observation(:ready)])
    assert :hold == reads.([observation(:merged)])
    assert :hold == stale.(%{adapters | read: fn _ -> throw(:offline) end})
    assert {:ok, :dispatch} == ReleaseMergeJournal.claim(journal, Map.put(@candidate, :mode, :merge))
    assert :hold == reads.([moved, moved])
  end

  defp merged_pr do
    %{
      "number" => 17,
      "state" => "closed",
      "draft" => false,
      "merged" => true,
      "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
      "head" => %{"sha" => @head, "repo" => %{"full_name" => @repo}},
      "merge_commit_sha" => @other
    }
  end

  defp json(value), do: {:ok, Jason.encode!(value)}

  defp observation(phase, base \\ @base), do: {:ok, %{candidate: @candidate, state: phase, current_base: base}}

  defp with_reads(adapters, observations) do
    {:ok, state} = Agent.start_link(fn -> observations end)
    %{adapters | read: fn @candidate -> Agent.get_and_update(state, fn [next | tail] -> {next, tail} end) end}
  end

  defp evidence(outcome, candidate \\ @candidate), do: {:ok, %{candidate: candidate, outcome: outcome, evidence: "run-id"}}
  defp tick(adapters, settings \\ @settings, journal \\ nil), do: OperatorBatchProgress.tick(settings, @candidate, journal, adapters)

  defp claim(state, action) do
    if MapSet.member?(state.claims, action) do
      {:claimed, state}
    else
      {:dispatch, %{state | claims: MapSet.put(state.claims, action)}}
    end
  end
end
