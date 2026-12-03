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
