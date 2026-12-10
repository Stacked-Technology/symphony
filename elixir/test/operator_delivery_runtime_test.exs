defmodule SymphonyElixir.OperatorDeliveryRuntimeTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.BatchCandidate
  alias SymphonyElixir.BatchFailureRouting
  alias SymphonyElixir.BatchIsolation
  alias SymphonyElixir.DeliveryLoop
  alias SymphonyElixir.ExecutionRegistry
  alias SymphonyElixir.GitHub.OperatorPublication
  alias SymphonyElixir.OperatorDeliveryRuntime
  alias SymphonyElixir.ReleaseMergeJournal
  alias SymphonyElixir.ValidationLeases
  alias SymphonyElixir.ValidationReceiptStore

  @moduletag :tmp_dir
  @repo "example/project"
  @target "delivery/integration"
  @namespace "ops/draft"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @merged String.duplicate("d", 40)
  @scope %{"repository" => @repo, "target" => @target}
  @candidate %{repository: @repo, target: @target, number: 7, base: @base, head: @head, tree: @tree}
  @wire Map.new(@candidate, fn {k, value} -> {Atom.to_string(k), value} end)
  @settings %{
    repository: @repo,
    target: @target,
    candidate_namespace: @namespace,
    actor_id: 42,
    gh_path: "/fake/gh",
    checkout: "/fake/operator/checkout",
    identity: %{name: "Symphony", email: "symphony@example.com", timestamp: 1},
    required_check: "required-ci",
    mode: :merge
  }
  @ops ~w(delivery_load delivery_validate delivery_failure delivery_claim delivery_reconcile delivery_finish
          progress_policy progress_claim progress_request_admission progress_admission progress_review progress_next progress_finish)
  @lookahead_ops ~w(progress_speculation_plan progress_speculation_claim progress_speculation_validate)
  @window %{
    max_wait_ms: 90_000,
    budget: 20,
    default_cost: %{validation: 1, conflict: 1},
    component_costs: %{}
  }
  @pr_path "/repos/#{@repo}/pulls/7"
  @head_path "/repos/#{@repo}/git/commits/#{@head}"
  @merge_path "/repos/#{@repo}/git/commits/#{@merged}"
  @branch_path "/repos/#{@repo}/branches/delivery%2Fintegration"

  test "default remains unchanged and invalid or conflicting configurations do not start", %{tmp_dir: dir} do
    config = setup_config(dir, fn _, _ -> flunk() end)
    assert {:ok, []} == OperatorDeliveryRuntime.child_specs(nil, [])
    assert {:ok, [:legacy]} == OperatorDeliveryRuntime.child_specs(%{enabled: false}, [:legacy])
    assert {:ok, [%{id: OperatorDeliveryRuntime}]} = OperatorDeliveryRuntime.child_specs(config, [])
    assert {:error, :conflicting_delivery_drivers} == OperatorDeliveryRuntime.child_specs(config, [:legacy])
    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.child_specs(%{}, [])
    bad_interval = %{config | interval_ms: 0}
    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.child_specs(bad_interval, [])

    assert {:error, :invalid_operator_delivery_configuration} ==
             OperatorDeliveryRuntime.child_specs(%{config | draft_journal: config.merge_journal}, [])

    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.start_link(%{})
    partial = put_in(config.command.operations, ["progress_rebase_plan" | @ops])
    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.child_specs(partial, [])

    invalid_opt_ins = [
      %{integration_window: @window},
      %{integration_window: %{}},
      %{integration_window: :automatic},
      %{speculation: true},
      %{speculation: :yes}
    ]

    for opt_in <- invalid_opt_ins do
      assert {:error, :invalid_operator_delivery_configuration} ==
               OperatorDeliveryRuntime.child_specs(Map.merge(config, opt_in), [])
    end

    bad_costs =
      config
      |> Map.put(:integration_window, %{@window | component_costs: MapSet.new(["app"])})
      |> put_in([:command, :operations], ["delivery_window" | @ops])

    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.child_specs(bad_costs, [])
    assert {:error, :operator_delivery_dependencies_unavailable} == OperatorDeliveryRuntime.start_loop(config)
  end

  test "starts one real loop and asks progression before loading new inventory", %{tmp_dir: dir} do
    owner = self()

    config =
      setup_config(dir, fn operation, args ->
        send(owner, {operation, args})

        case operation do
          "progress_next" ->
            response(args, %{"status" => "idle"})

          "delivery_load" ->
            assert args["limit"] == 128
            response(Map.delete(args, "limit"), %{"status" => "ready", "base" => @base, "eligible" => [], "completed" => []})
        end
      end)

    parent = start_supervised!({OperatorDeliveryRuntime, config})

    assert Enum.sort(Enum.map(Supervisor.which_children(parent), &elem(&1, 0))) ==
             Enum.sort([DeliveryLoop, OperatorPublication, ReleaseMergeJournal])

    assert_receive {"progress_next", %{"scope" => @scope}}, 1000
    assert_receive {"delivery_load", %{"scope" => @scope}}, 1000
    assert is_pid(:global.whereis_name({DeliveryLoop, @repo, @target}))
  end

  test "the built-in loader applies verified queue metadata and selects an urgent dependency prefix", %{tmp_dir: dir} do
    base = init_target(dir)
    a = fixture_commit(dir, base, "one")
    b = fixture_commit(dir, base, "two")
    c = fixture_commit(dir, base, "later")
    rows = [wire_row("a", a, "one", 1), wire_row("b", b, "two", 8, ["a"]), wire_row("c", c, "later", 0)]
    receiver = self()
    mode = start_supervised!({Agent, fn -> :forged end})

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "idle"})

        "delivery_load", args ->
          response(Map.delete(args, "limit"), %{"status" => "ready", "base" => base, "eligible" => rows, "completed" => []})

        "delivery_window", %{"base" => ^base, "changesets" => changes} = args ->
          assert changes == Enum.map(rows, &Map.take(&1, ["id", "commit"]))
          phase = Agent.get(mode, & &1)
          send(receiver, {:window_read, phase})
          response(args, %{"status" => "ready", "available_slots" => 1, "changesets" => window_rows(changes, phase)})

        "delivery_validate", args ->
          send(receiver, {:validated, args["candidate"]})
          response(args, %{"status" => "passed", "key" => "window-validated"})

        "delivery_claim", args ->
          send(receiver, {:normal_claim, args["intent"]})
          {:hold, :unknown}
      end)

    config =
      config
      |> put_in([:settings, :checkout], dir)
      |> put_in([:command, :operations], ["delivery_window" | @ops])
      |> Map.merge(%{integration_window: @window, interval_ms: 40})

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:window_read, :forged}, 1_000
    refute_receive {:validated, _}, 120

    Agent.update(mode, fn _ -> :ordinary end)
    assert_receive {:window_read, :ordinary}, 1_000
    refute_receive {:validated, _}, 120

    Agent.update(mode, fn _ -> :urgent end)
    assert_receive {:validated, %{"base" => ^base, "changesets" => [^a, ^b]} = candidate}, 2_000
    assert_receive {:normal_claim, %{"candidate" => ^candidate, "validation_key" => "window-validated"}}, 2_000
    loop = runtime_loop()
    assert :ok = DeliveryLoop.pause(loop)
    refute_received {:validated, %{"changesets" => [^a, ^b, ^c]}}

    Agent.update(mode, fn _ -> :expired end)
    assert :ok = DeliveryLoop.resume(loop)
    assert_receive {:validated, %{"base" => ^base, "changesets" => [^a, ^b, ^c]}}, 2_000
  end

  test "a verified pending predecessor grants one speculative dispatch across restart and revalidates its landed base", %{tmp_dir: dir} do
    fixture = speculation_fixture(dir)
    receiver = self()
    state = start_supervised!({Agent, fn -> %{phase: :bad_projection, granted: false} end})
    config = speculation_config(dir, state, fixture, receiver)

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:projected, :bad_projection}, 2_000
    refute_receive {:speculation_claim, _, _}, 120

    Agent.update(state, &%{&1 | phase: :pending})
    assert_receive {:speculation_claim, "dispatch", projected}, 2_000
    assert projected == wire_candidate(fixture.projected, [:base, :head, :tree, :changesets])
    assert_receive {:speculation_checked, ^projected}, 2_000
    assert_received {:projected, :pending}
    refute_receive {:projected, :pending}, 150
    refute_received {:speculation_claim, _, _}
    refute_received {:normal_claim, _}

    assert :ok == stop_supervised(OperatorDeliveryRuntime)
    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:speculation_claim, "claimed", ^projected}, 2_000
    assert_received {:projected, :pending}
    refute_receive {:projected, :pending}, 150
    refute_received {:speculation_checked, _}
    refute_received {:normal_claim, _}

    assert {:ok, :dispatch} = ReleaseMergeJournal.claim(ReleaseMergeJournal, Map.put(fixture.predecessor, :mode, :merge))
    Agent.update(state, &%{&1 | phase: :merging})
    landed = fixture.landed.head
    assert_receive {:progress_finished, ^landed}, 2_000
    assert_receive {:ready_inventory, :finished}, 2_000
    refute_receive {:normal_check, _}, 120

    Agent.update(state, &%{&1 | phase: :ready})
    assert_receive {:normal_check, %{"base" => ^landed} = normal}, 2_000
    assert normal == wire_candidate(fixture.landed_candidate, [:base, :head, :tree, :changesets])
    assert normal["tree"] == projected["tree"] and normal["head"] != projected["head"]
    assert_receive {:normal_claim, %{"candidate" => ^normal, "validation_key" => "landed-proof"}}, 2_000
    refute_received {:speculation_checked, _}
  end

  test "a failed target read holds ready inventory without validating it", %{tmp_dir: dir} do
    fixture = speculation_fixture(dir)
    state = start_supervised!({Agent, fn -> %{phase: :ready, granted: true} end})
    receiver = self()

    config =
      speculation_config(dir, state, fixture, receiver)
      |> put_in([:candidate_ref, :base], fn @repo, @target ->
        send(receiver, :target_lookup)
        exit(:connection_lost)
      end)
      |> Map.put(:interval_ms, 30_000)

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive :target_lookup, 2_000
    assert_runtime_hold(:state_unavailable)
    refute_received {:normal_check, _}
    refute_received {:normal_claim, _}
  end

  test "an unverified pending proposal holds without falling through to normal validation", %{tmp_dir: dir} do
    fixture = speculation_fixture(dir)
    state = start_supervised!({Agent, fn -> %{phase: :pending, granted: false} end})
    receiver = self()
    config = Map.put(speculation_config(dir, state, fixture, receiver), :interval_ms, 30_000)

    cases = [
      {:unavailable_progress, :state_unavailable},
      {:lost_base_commit, :speculation_unverified},
      {:malformed_projection, :speculation_unverified},
      {:lost_plan_worker, :speculation_unverified},
      {:forged_claim, :speculative_validation_unconfirmed}
    ]

    for {fault, expected} <- cases do
      start_supervised!({OperatorDeliveryRuntime, with_speculation_fault(config, fault, receiver)})
      assert_receive {:speculation_fault, ^fault, worker}, 2_000
      if fault == :lost_plan_worker, do: Process.exit(worker, :kill)
      assert_runtime_hold(expected)
      refute_received {:speculation_checked, _}
      refute_received {:normal_check, _}
      refute_received {:normal_claim, _}
      assert :ok == stop_supervised(OperatorDeliveryRuntime)
    end
  end

  test "a draft readied during observation stays pending without sending another readiness write", %{tmp_dir: dir} do
    ready = start_supervised!({Agent, fn -> false end})
    receiver = self()

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "ready", "candidate" => @wire})

        "progress_policy", %{"candidate" => @wire, "action" => "mark_ready", "proof" => %{"phase" => "draft"}} ->
          Agent.update(ready, fn _ -> true end)
          {:ok, %{"candidate" => @wire, "action" => "mark_ready", "status" => "allow"}}

        operation, _ ->
          send(receiver, {:unexpected_progress_command, operation})
          {:hold, :unknown}
      end)
      |> put_in([:settings, :runner], fn _, args, _ ->
        draft = not Agent.get(ready, & &1)
        if not draft and List.last(args) == @branch_path, do: send(receiver, :ready_observed)
        stale_rest(args, Map.put(@candidate, :draft, draft), @base)
      end)

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive :ready_observed, 2_000
    assert_runtime_hold(:state_unavailable)
    refute_received {:unexpected_progress_command, _}
  end

  test "a timed-out tick leaves the bounded speculative command able to finish cleanup", %{tmp_dir: dir} do
    fixture = speculation_fixture(dir)
    state = start_supervised!({Agent, fn -> %{phase: :pending, granted: false} end})
    receiver = self()
    config = speculation_config(dir, state, fixture, receiver)
    respond = config.command_runner

    runner = fn
      _plan, "progress_speculation_validate", args ->
        send(receiver, {:checking_speculation, self()})

        receive do
          :command_deadline ->
            send(receiver, :speculation_cleaned_up)
            response(args, %{"status" => "passed", "key" => "late-receipt"})
        after
          2_000 -> {:hold, :unknown}
        end

      plan, operation, args ->
        respond.(plan, operation, args)
    end

    config = Map.merge(config, %{command_runner: runner, interval_ms: 60_000, timeout_ms: 750})
    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:checking_speculation, command}, 2_000
    loop = runtime_loop()
    wait_for_tick(loop, 120)
    assert %{last_result: {:held, :tick_timed_out}} = DeliveryLoop.status(loop)
    assert Process.alive?(command)
    send(command, :command_deadline)
    assert_receive :speculation_cleaned_up
    refute_received {:normal_claim, _}
  end

  test "supervisor binds managed validation rather than accepting a worker-supplied subset validator", %{tmp_dir: dir} do
    isolation = %{
      max_validations: 8,
      evidence: fn _, _ -> flunk("no failed candidate") end,
      record: fn _, _, _ -> flunk("no failed candidate") end
    }

    config =
      setup_config(dir, fn
        "progress_next", args -> response(args, %{"status" => "idle"})
        "delivery_load", args -> response(Map.delete(args, "limit"), %{"status" => "ready", "base" => @base, "eligible" => [], "completed" => []})
      end)
      |> Map.put(:failure_isolation, isolation)

    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.child_specs(config, [])

    config =
      put_in(config, [:settings, :managed_validation], %{
        settings: %{launch: %{checkout: Path.join(dir, "isolated")}, components: %{}, suites: %{}, global_paths: []},
        job: fn _, _ -> {:error, :unverified} end
      })

    injected = put_in(config, [:failure_isolation, :validate], fn _, _, _ -> flunk("must not accept an injected validator") end)
    assert {:error, :invalid_operator_delivery_configuration} == OperatorDeliveryRuntime.child_specs(injected, [])
    assert {:ok, [_]} = OperatorDeliveryRuntime.child_specs(config, [])
    start_supervised!({OperatorDeliveryRuntime, config})
    loop = :global.whereis_name({DeliveryLoop, @repo, @target})
    state = :sys.get_state(loop)
    bound = state.adapters.failure_isolation
    assert Map.delete(bound, :validate) == isolation
    assert is_function(bound.validate, 3)
    assert bound.validate.(%{repository: @repo, target: @target}, %{}, :probe) == {:error, :unverified}
  end

  unless Code.ensure_loaded?(BatchIsolation) and function_exported?(BatchIsolation, :run, 4) and
           Code.ensure_loaded?(BatchFailureRouting) and function_exported?(BatchFailureRouting, :route, 4) do
    @tag skip: "Requires the validation branch's grouped isolation interfaces"
  end

  test "supervised isolation defers a failing dependency group and freshly checks the independent survivor", %{tmp_dir: dir} do
    {repo, base, rows} = group_inventory(dir)
    [%{"commit" => parent}, %{"commit" => good}, %{"commit" => child}] = rows
    atom_scope = %{repository: @repo, target: @target}
    receiver = self()
    logs = start_supervised!({Agent, fn -> %{} end}, id: :group_diagnostics)
    managed = group_validator(dir, repo, base, logs)

    submissions =
      for %{"id" => id} <- rows, do: %{changeset: id, issue_id: "issue-" <> id, worker_id: "worker-" <> id}

    isolation = %{
      max_validations: 10,
      evidence: fn ^atom_scope, %{base: ^base, changesets: [^parent, ^good, ^child]} ->
        {:ok, submissions, fn key -> Agent.get(logs, &Map.get(&1, key)) end}
      end,
      record: fn ^atom_scope, original, routes ->
        send(receiver, {:group_routes, original, routes})
        :ok
      end
    }

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "idle"})

        "delivery_load", args ->
          response(Map.delete(args, "limit"), %{"status" => "ready", "base" => base, "eligible" => rows, "completed" => []})

        "delivery_claim", args ->
          send(receiver, {:group_claim, args["intent"]})
          {:hold, :unknown}
      end)
      |> put_in([:settings, :checkout], repo)
      |> put_in([:settings, :managed_validation], managed)
      |> Map.put(:failure_isolation, isolation)

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:group_validation, [^parent, ^good, ^child], %{outcome: :failed}}, 3_000
    assert_receive {:group_validation, [^parent, ^child], %{outcome: :failed}}, 3_000
    assert_receive {:group_validation, [^good], %{outcome: :passed, key: probe_key}}, 3_000
    assert_receive {:group_validation, [^good], %{outcome: :passed, key: final_key}}, 3_000
    assert probe_key != final_key

    assert_receive {:group_routes, %{changesets: [^parent, ^good, ^child]}, routes}, 3_000

    assert [
             %{submission: %{changeset: "parent"}, kind: :dependency_group, dependency_group: ["parent", "child"], log_ref: log},
             %{submission: %{changeset: "child"}, kind: :dependency_group, dependency_group: ["parent", "child"], log_ref: log}
           ] = routes

    assert is_binary(log)
    refute_received {:group_validation, _, _}
    assert_receive {:group_claim, %{"candidate" => %{"base" => ^base, "changesets" => [^good]}, "validation_key" => ^final_key}}, 3_000
  end

  test "unknown or forged pending state holds and cannot start new inventory", %{tmp_dir: dir} do
    owner = self()

    for value <- [:unknown, :wrong] do
      config =
        setup_config(dir, fn "progress_next", args ->
          send(owner, {:observed, value})

          case value do
            :unknown -> throw(:unavailable)
            :wrong -> response(args, %{"status" => "ready", "candidate" => %{@wire | "number" => -1}})
          end
        end)

      start_supervised!({OperatorDeliveryRuntime, config})
      assert_receive {:observed, ^value}, 1000
      assert :ok == stop_supervised(OperatorDeliveryRuntime)
    end
  end

  test "normal loop reopens the durable claim and completes without approval or another write", %{tmp_dir: dir} do
    test = self()

    intent = Map.put(@candidate, :mode, :merge)
    config = setup_config(dir, fn _, _ -> flunk() end)
    {:ok, journal} = ReleaseMergeJournal.start_link(config.merge_journal)
    assert {:ok, :dispatch} == ReleaseMergeJournal.claim(journal, intent)
    GenServer.stop(journal)

    for verdict <- [:finished, :forged, :missing] do
      config =
        setup_config(dir, fn
          "progress_next", args ->
            response(args, %{"status" => "ready", "candidate" => @wire})

          "progress_finish", args ->
            send(test, {:finish, args})

            case verdict do
              :finished -> response(args, %{"status" => "finished"})
              :forged -> response(%{args | "merge_commit" => @head}, %{"status" => "finished"})
              :missing -> {:hold, :unknown}
            end
        end)

      config =
        put_in(config, [:settings, :runner], fn _, args, _ ->
          assert Enum.at(args, 10) == "GET"
          rest(List.last(args))
        end)

      start_supervised!({OperatorDeliveryRuntime, config})
      assert_receive {:finish, %{"scope" => @scope, "candidate" => @wire, "merge_commit" => @merged}}, 1000
      assert {:ok, {:confirmed, @merged}} == ReleaseMergeJournal.lookup(ReleaseMergeJournal, Map.put(@candidate, :mode, :merge))
      assert :ok == stop_supervised(OperatorDeliveryRuntime)
    end
  end

  test "normal stale loop locally rebases, durably requeues, then validates a fresh candidate", %{tmp_dir: dir} do
    {old, target, original} = prepare_local_git(dir)
    wire = wire_candidate(Map.merge(old, %{repository: @repo, target: @target, number: 7}))
    owner = self()
    {:ok, state} = Agent.start_link(fn -> nil end)
    changesets = [%{"id" => "issue-1", "commit" => original}]

    config =
      setup_config(dir, fn
        "progress_next", args ->
          status = if Agent.get(state, & &1), do: %{"status" => "idle"}, else: %{"status" => "ready", "candidate" => wire}
          response(args, status)

        "progress_rebase_plan", args ->
          assert args == %{"scope" => @scope, "candidate" => wire, "new_base" => target}
          response(args, %{"status" => "planned", "changesets" => changesets})

        "progress_requeue", args ->
          assert args["candidate"] == wire
          assert args["new_base"] == target
          assert args["changesets"] == changesets
          assert args["issues"] == []
          assert [%{"id" => "issue-1", "original" => ^original, "rebased" => rebased}] = args["replacements"]
          assert rebased != original
          assert git(dir, ["rev-parse", rebased <> "^1"]) == target
          Agent.update(state, fn _ -> args end)
          response(args, %{"status" => "requeued"})

        "delivery_load", args ->
          assert %{"replacements" => [%{"rebased" => rebased}]} = Agent.get(state, & &1)
          ready = %{"id" => "issue-1", "commit" => rebased, "paths" => ["one.txt"], "dependencies" => [], "priority" => 0}
          response(Map.delete(args, "limit"), %{"status" => "ready", "base" => target, "eligible" => [ready], "completed" => []})

        "delivery_validate", args ->
          send(owner, {:fresh_validation, args["candidate"], Agent.get(state, & &1)["rebuilt"]})
          response(args, %{"status" => "passed", "key" => "fresh-rebuilt-proof"})

        "delivery_claim", args ->
          send(owner, {:fresh_claim, args["intent"]})
          # Stop before any remote publication; the persisted intent must
          # contain the fresh proof, not the superseded batch's proof.
          {:hold, :unknown}
      end)

    config =
      config
      |> put_in([:settings, :checkout], dir)
      |> put_in([:settings, :runner], fn _, args, _ -> stale_rest(args, old, target) end)
      |> put_in([:command, :operations], @ops ++ ~w(progress_rebase_plan progress_requeue))
      |> Map.put(:interval_ms, 100)

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:fresh_validation, %{"base" => ^target} = validated, rebuilt}, 4000
    assert validated == rebuilt
    assert_receive {:fresh_claim, %{"candidate" => ^rebuilt, "validation_key" => "fresh-rebuilt-proof"}}, 4000
  end

  test "stale progression holds without paired commands or while a merge write is unresolved", %{tmp_dir: dir} do
    owner = self()
    shape = %{base: @base, head: @head, tree: @tree}

    for uncertain <- [false, true] do
      config =
        setup_config(dir, fn "progress_next", args ->
          if uncertain, do: ReleaseMergeJournal.claim(ReleaseMergeJournal, Map.put(@candidate, :mode, :merge))
          response(args, %{"status" => "ready", "candidate" => @wire})
        end)

      ops = if uncertain, do: @ops ++ ~w(progress_rebase_plan progress_requeue), else: @ops

      configured =
        config
        |> put_in([:command, :operations], ops)
        |> put_in([:settings, :runner], fn _, args, _ ->
          if List.last(args) == @branch_path, do: send(owner, :moved_base_observed)
          stale_rest(args, shape, @merged)
        end)

      start_supervised!({OperatorDeliveryRuntime, configured})
      assert_receive :moved_base_observed, 1000
      loop = :global.whereis_name({DeliveryLoop, @repo, @target})
      DeliveryLoop.pause(loop)
      wait_for_tick(loop, 100)
      assert :ok == stop_supervised(OperatorDeliveryRuntime)
    end
  end

  test "a current ready batch awaiting admission keeps the next inventory held", %{tmp_dir: dir} do
    owner = self()

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "ready", "candidate" => @wire})

        "progress_admission", args ->
          send(owner, :admission_waiting)
          response(args, %{"status" => "pending"})
      end)

    shape = %{base: @base, head: @head, tree: @tree, draft: false}
    config = put_in(config, [:settings, :runner], fn _, args, _ -> stale_rest(args, shape, @base) end)
    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive :admission_waiting, 1000
    loop = :global.whereis_name({DeliveryLoop, @repo, @target})
    DeliveryLoop.pause(loop)
    wait_for_tick(loop, 100)
  end

  test "recorded terminal failure holds the active intent and hands off one logical request across restarts", %{tmp_dir: dir} do
    owner = self()
    phase = start_supervised!({Agent, fn -> :unknown end})
    queue = start_supervised!(%{id: :recovery_queue, start: {Agent, :start_link, [fn -> MapSet.new() end]}})
    failure = %{"status" => "failed", "kind" => "unattributed", "run_id" => 1234, "attempt" => 2}
    evidence = %{run_id: 1234, attempt: 2}
    claim = Map.put(@candidate, :mode, :merge)

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "ready", "candidate" => @wire})

        "progress_admission", args ->
          mode = Agent.get(phase, & &1)
          send(owner, {:observed, mode})
          response(args, if(mode == :unknown, do: %{"status" => "unknown"}, else: failure))

        "progress_recovery", args ->
          send(owner, {:handoff, args})
          Agent.update(queue, &MapSet.put(&1, args["request_id"]))
          if Agent.get(phase, & &1) == :drop_reply, do: {:hold, :unknown}, else: response(args, %{"status" => "accepted"})

        unexpected, _ ->
          send(owner, {:unsafe_operation, unexpected})
          {:hold, :unknown}
      end)

    shape = %{base: @base, head: @head, tree: @tree, draft: false}

    config =
      config
      |> put_in([:settings, :runner], fn _, args, _ -> stale_rest(args, shape, @base) end)
      |> put_in([:command, :operations], ["progress_recovery" | @ops])

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:observed, :unknown}, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert {:ok, :not_found} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, evidence)
    refute_received {:handoff, _}

    Agent.update(phase, fn _ -> :drop_reply end)
    assert :ok = DeliveryLoop.resume(runtime_loop())
    assert_receive {:handoff, params}, 1000
    assert %{"candidate" => @wire, "kind" => "unattributed", "request_id" => id, "run_id" => 1234, "attempt" => 2} = params
    assert map_size(params) == 5
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert %{last_result: {:held, :batch_recovery_waiting}} = DeliveryLoop.status(runtime_loop())
    assert {:ok, ^id, :pending} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, evidence)
    assert :ok == stop_supervised(OperatorDeliveryRuntime)

    Agent.update(phase, fn _ -> :accept end)
    flush_observed()
    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:observed, :accept}, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert %{last_result: {:held, :batch_recovery_waiting}} = DeliveryLoop.status(runtime_loop())
    refute_received {:handoff, _}

    # Fast-forward only the persisted clock fence in this fixture. Journal
    # tests exercise the real cooldown boundaries without using sleeps.
    key = {:recovery, claim, evidence.run_id, evidence.attempt}

    :sys.replace_state(ReleaseMergeJournal, fn table ->
      assert [{^key, {1, :pending, 1, retry_at}}] = :dets.lookup(table, key)
      assert retry_at > System.system_time(:millisecond)
      assert :ok = :dets.insert(table, {key, {1, :pending, 1, 0}})
      table
    end)

    assert :ok = DeliveryLoop.resume(runtime_loop())
    assert_receive {:handoff, ^params}, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert {:ok, ^id, :handed_off} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, evidence)
    assert :ok == stop_supervised(OperatorDeliveryRuntime)
    flush_observed()

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:observed, :accept}, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert %{last_result: {:held, :batch_recovery_handed_off}} = DeliveryLoop.status(runtime_loop())
    assert {:ok, :unclaimed} = ReleaseMergeJournal.lookup(ReleaseMergeJournal, claim)
    assert Agent.get(queue, &MapSet.to_list/1) == [id]
    refute_received {:handoff, _}
    refute_received {:unsafe_operation, _}
  end

  test "without a recovery adapter the request stays pending, and a merge claim blocks new requests", %{tmp_dir: dir} do
    owner = self()
    evidence = %{run_id: 1234, attempt: 1}
    claim = Map.put(@candidate, :mode, :merge)
    phase = start_supervised!({Agent, fn -> 1 end})

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "ready", "candidate" => @wire})

        "progress_admission", args ->
          attempt = Agent.get(phase, & &1)
          send(owner, {:observed_failure, attempt})
          response(args, %{"status" => "failed", "kind" => "unattributed", "run_id" => evidence.run_id, "attempt" => attempt})

        unexpected, _ ->
          send(owner, {:unsafe_operation, unexpected})
          {:hold, :unknown}
      end)

    shape = %{base: @base, head: @head, tree: @tree, draft: false}
    config = put_in(config, [:settings, :runner], fn _, args, _ -> stale_rest(args, shape, @base) end)

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive {:observed_failure, 1}, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert %{last_result: {:held, :batch_recovery_recorded}} = DeliveryLoop.status(runtime_loop())
    assert {:ok, id, :pending} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, evidence)

    assert {:ok, :dispatch} = ReleaseMergeJournal.claim(ReleaseMergeJournal, claim)
    Agent.update(phase, fn _ -> 2 end)
    assert :ok = DeliveryLoop.resume(runtime_loop())
    assert_receive {:observed_failure, 2}, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert %{last_result: {:held, :recovery_unverified}} = DeliveryLoop.status(runtime_loop())
    assert {:ok, :not_found} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, %{evidence | attempt: 2})
    assert {:ok, ^id, :pending} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, evidence)
    refute_received {:unsafe_operation, _}
  end

  test "exhausted handoff stays held without reaching the worker queue again", %{tmp_dir: dir} do
    owner = self()
    claim = Map.put(@candidate, :mode, :merge)
    evidence = %{run_id: 1234, attempt: 1}
    path = Path.join(dir, "merge.dets")
    assert {:ok, writer} = ReleaseMergeJournal.start_link(path)
    assert {:ok, id, :pending} = ReleaseMergeJournal.record_recovery(writer, claim, evidence)

    for start <- [0, 15_000, 75_000] do
      assert {:ok, ^id, :dispatch} = ReleaseMergeJournal.reserve_recovery(writer, claim, evidence, start)
    end

    assert :ok = GenServer.stop(writer)

    config =
      setup_config(dir, fn
        "progress_next", args ->
          response(args, %{"status" => "ready", "candidate" => @wire})

        "progress_admission", args ->
          send(owner, :exhausted_observed)
          response(args, %{"status" => "failed", "kind" => "unattributed", "run_id" => 1234, "attempt" => 1})

        unexpected, _ ->
          send(owner, {:unsafe_operation, unexpected})
          {:hold, :unknown}
      end)

    shape = %{base: @base, head: @head, tree: @tree, draft: false}

    config =
      config
      |> put_in([:settings, :runner], fn _, args, _ -> stale_rest(args, shape, @base) end)
      |> put_in([:command, :operations], ["progress_recovery" | @ops])

    start_supervised!({OperatorDeliveryRuntime, config})
    assert_receive :exhausted_observed, 1000
    assert :ok = DeliveryLoop.pause(runtime_loop())
    wait_for_tick(runtime_loop(), 100)
    assert %{last_result: {:held, :batch_recovery_exhausted}} = DeliveryLoop.status(runtime_loop())
    assert {:ok, ^id, :pending} = ReleaseMergeJournal.lookup_recovery(ReleaseMergeJournal, claim, evidence)
    assert {:ok, :unclaimed} = ReleaseMergeJournal.lookup(ReleaseMergeJournal, claim)
    refute_received {:unsafe_operation, _}
  end

  defp flush_observed do
    receive do
      {:observed, _} -> flush_observed()
    after
      0 -> :ok
    end
  end

  defp group_inventory(dir) do
    repo = Path.join(dir, "source")
    File.mkdir!(repo)
    init_target(repo)
    File.mkdir!(Path.join(repo, "app"))
    File.write!(Path.join(repo, "app/actual"), "pass")
    File.write!(Path.join(repo, "app/expected"), "pass")
    git(repo, ~w(add app))
    git(repo, ~w(commit -qm fixture))
    base = git(repo, ~w(rev-parse HEAD))

    good = fixture_commit(repo, base, "app/independent")
    parent = fixture_commit(repo, base, "app/prerequisite")
    child = fixture_commit(repo, parent, "app/actual")

    rows = [
      wire_row("parent", parent, "app/prerequisite", 3),
      wire_row("good", good, "app/independent", 2),
      wire_row("child", child, "app/actual", 1, ["parent"])
    ]

    {repo, base, rows}
  end

  defp group_validator(dir, repo, base, logs) do
    checkout = Path.join(dir, "isolated")
    git(repo, ["worktree", "add", "--detach", checkout, base])
    File.chmod!(checkout, 0o700)
    ledger_dir = Path.join(dir, "validation-store")
    File.mkdir!(ledger_dir)
    File.chmod!(ledger_dir, 0o700)

    verify = fn
      %{proof: "trusted:" <> key, key: key} -> :ok
      _ -> :error
    end

    {:ok, receipts} = ValidationReceiptStore.open(ledger_dir, verify)
    ledger = start_supervised!({ValidationLeases, {Path.join(ledger_dir, "leases.dets"), verify}})
    placement = %{architecture: "arm64", isolation_pool: "fixture", slots: 1}
    receiver = self()
    checked = start_supervised!({Agent, fn -> %{} end}, id: :checking_candidates)

    settings = %{
      registry: group_registry(placement),
      worker_id: "fixture",
      validation_leases: ledger,
      receipt_store: receipts,
      components: %{"app" => %{paths: ["app"], depends_on: []}},
      suites: %{"check" => %{components: ["app"], kind: :deterministic}},
      global_paths: [],
      launch: %{
        checkout: checkout,
        owner_uid: File.stat!(checkout).uid,
        commands: %{"check" => {trusted_cmp(dir), ["app/actual", "app/expected"]}},
        snapshot: &validation_snapshot/1,
        timeout_ms: 2_000,
        log_bytes: 512,
        capture_log: fn key, _, _ ->
          Agent.update(logs, &Map.put(&1, key, "diagnostic-" <> key))
          :ok
        end
      },
      archive: fn archived ->
        commits = Agent.get(checked, &Map.fetch!(&1, archived.evidence.candidate.head))
        send(receiver, {:group_validation, commits, archived})
        if archived.outcome == :passed, do: {:ok, %{}, "trusted:" <> archived.key}, else: {:ok, :terminal}
      end
    }

    digest = String.duplicate("f", 64)

    job = fn _, candidate ->
      Agent.update(checked, &Map.put(&1, candidate.head, candidate.changesets))
      git(checkout, ["switch", "--detach", candidate.head])
      paths = git(repo, ["diff", "--name-only", "--no-renames", candidate.base, candidate.head])

      {:ok,
       %{
         owner: "fixture-" <> candidate.head,
         candidate: Map.take(candidate, [:head, :tree]),
         suite: "check",
         changed_paths: String.split(paths, "\n", trim: true),
         placement: placement,
         validation_input: %{
           architecture: placement.architecture,
           inputs: %{"fixture" => digest},
           mode: :deterministic,
           toolchain: digest,
           environment: digest,
           policy: digest
         }
       }}
    end

    %{settings: settings, job: job}
  end

  defp group_registry(placement) do
    state = start_supervised!({Agent, fn -> {0, %{}} end}, id: :fixture_capacity)
    worker = Map.merge(placement, %{id: "fixture", tier: :local, free_slots: 1, cost_score: 0, queue_depth: 0})

    options = %{
      workers: [%{placement: worker, adapter: :local_validation}],
      clock: fn -> 100 end,
      stale_after_ms: 60,
      load: fn ->
        {rev, claims} = Agent.get(state, & &1)
        {:ok, rev, claims}
      end,
      compare_and_swap: fn revision, claims ->
        Agent.get_and_update(state, fn
          {^revision, _} -> {:ok, {revision + 1, claims}}
          other -> {:unknown, other}
        end)
      end
    }

    pid = start_supervised!({ExecutionRegistry, options})
    :ok = ExecutionRegistry.heartbeat(pid, "fixture", :local_validation, 100, 1, 0)
    pid
  end

  defp validation_snapshot(checkout) do
    head = git(checkout, ~w(rev-parse HEAD))
    tree = git(checkout, ["rev-parse", "HEAD^{tree}"])
    clean = git(checkout, ~w(status --porcelain --untracked-files=no)) == ""
    {:ok, %{head: head, tree: tree, tracked_clean: clean}}
  end

  defp trusted_cmp(dir) do
    executable = System.find_executable("cmp")

    if :os.type() == {:unix, :darwin} do
      executable
    else
      path = Path.join(dir, "trusted-cmp")
      File.cp!(executable, path)
      File.chmod!(path, 0o700)
      path
    end
  end

  defp window_rows(changes, phase) do
    age = if phase == :expired, do: @window.max_wait_ms, else: 0

    Enum.map(changes, fn row ->
      if phase == :forged and row["id"] == "b" do
        Map.merge(row, %{"commit" => @head, "age_ms" => @window.max_wait_ms, "urgent" => true, "components" => ["app"]})
      else
        Map.merge(row, %{"age_ms" => age, "urgent" => phase == :urgent and row["id"] == "b", "components" => ["app"]})
      end
    end)
  end

  defp speculation_fixture(dir) do
    base = init_target(dir)
    before = fixture_commit(dir, base, "first")
    original = fixture_commit(dir, base, "second")
    {:ok, prior} = BatchCandidate.prepare(dir, base, [before], @settings.identity)
    {:ok, next} = BatchCandidate.prepare(dir, base, [original], @settings.identity)
    {:ok, %{candidate: projected, rebased: [%{commit: projected_commit}]}} = BatchCandidate.rebase(dir, next, prior.head, @settings.identity)
    landed = git(dir, ["commit-tree", prior.tree, "-p", base, "-p", prior.head, "-m", "Merge predecessor"])
    {:ok, %{candidate: landed_candidate, rebased: [%{commit: landed_commit}]}} = BatchCandidate.rebase(dir, next, landed, @settings.identity)

    %{
      predecessor: Map.merge(Map.drop(prior, [:changesets]), %{repository: @repo, target: @target, number: 7}),
      old_tree: git(dir, ["rev-parse", base <> "^{tree}"]),
      projected: projected,
      projected_row: wire_row("next", projected_commit, "second", 0, ["first"]),
      landed: %{head: landed, tree: prior.tree},
      landed_candidate: landed_candidate,
      landed_row: wire_row("next", landed_commit, "second", 0, ["first"])
    }
  end

  defp speculation_config(dir, state, fixture, receiver) do
    wire = wire_candidate(fixture.predecessor)

    config =
      setup_config(dir, fn operation, args ->
        speculation_response(operation, args, state, fixture, receiver)
      end)

    config
    |> put_in([:settings, :checkout], dir)
    |> put_in([:settings, :runner], fn _, args, _ ->
      if Agent.get(state, & &1.phase) in [:merging, :finished, :ready],
        do: merged_rest(args, fixture.predecessor, fixture.landed.head),
        else: stale_rest(args, Map.put(fixture.predecessor, :draft, false), wire["base"])
    end)
    |> put_in([:candidate_ref, :base], fn @repo, @target ->
      if Agent.get(state, & &1.phase) in [:merging, :finished, :ready], do: {:ok, fixture.landed.head}, else: {:ok, wire["base"]}
    end)
    |> put_in([:candidate_ref, :commit], fn @repo, sha ->
      assert sha == wire["base"]
      {:ok, %{head: sha, tree: fixture.old_tree}}
    end)
    |> put_in([:command, :operations], @ops ++ @lookahead_ops)
    |> Map.merge(%{speculation: true, interval_ms: 50})
  end

  defp speculation_response("progress_next", args, state, fixture, _receiver) do
    if Agent.get(state, & &1.phase) in [:finished, :ready] do
      response(args, %{"status" => "idle"})
    else
      response(args, %{"status" => "ready", "candidate" => wire_candidate(fixture.predecessor)})
    end
  end

  defp speculation_response("progress_admission", args, _state, _fixture, _receiver),
    do: response(args, %{"status" => "pending"})

  defp speculation_response("progress_speculation_plan", args, state, fixture, receiver) do
    assert args == %{"scope" => @scope, "candidate" => wire_candidate(fixture.predecessor), "limit" => 128}
    phase = Agent.get(state, & &1.phase)
    send(receiver, {:projected, phase})

    response(args, %{
      "status" => "projected",
      "base" => fixture.predecessor.head,
      "base_tree" => if(phase == :bad_projection, do: fixture.old_tree, else: fixture.predecessor.tree),
      "available_slots" => 1,
      "eligible" => [fixture.projected_row],
      "completed" => ["first"]
    })
  end

  defp speculation_response("progress_speculation_claim", args, state, fixture, receiver) do
    assert args["candidate"]["base"] == fixture.predecessor.head

    status =
      Agent.get_and_update(state, fn
        %{phase: :pending, granted: false} = current -> {"dispatch", %{current | granted: true}}
        %{phase: :pending, granted: true} = current -> {"claimed", current}
        other -> {"stale", other}
      end)

    send(receiver, {:speculation_claim, status, args["candidate"]})
    response(args, %{"status" => status})
  end

  defp speculation_response("progress_speculation_validate", args, _state, _fixture, receiver) do
    send(receiver, {:speculation_checked, args["candidate"]})
    response(args, %{"status" => "passed", "key" => "speculative-proof"})
  end

  defp speculation_response("progress_finish", args, state, fixture, receiver) do
    assert args["merge_commit"] == fixture.landed.head
    Agent.update(state, &%{&1 | phase: :finished})
    send(receiver, {:progress_finished, args["merge_commit"]})
    response(args, %{"status" => "finished"})
  end

  defp speculation_response("delivery_load", args, state, fixture, receiver) do
    phase = Agent.get(state, & &1.phase)
    assert phase in [:finished, :ready]
    send(receiver, {:ready_inventory, phase})
    {base, row} = if phase == :ready, do: {fixture.landed.head, fixture.landed_row}, else: {fixture.predecessor.head, fixture.projected_row}
    response(Map.delete(args, "limit"), %{"status" => "ready", "base" => base, "eligible" => [row], "completed" => ["first"]})
  end

  defp speculation_response("delivery_validate", args, _state, _fixture, receiver) do
    send(receiver, {:normal_check, args["candidate"]})
    response(args, %{"status" => "passed", "key" => "landed-proof"})
  end

  defp speculation_response("delivery_claim", args, _state, _fixture, receiver) do
    send(receiver, {:normal_claim, args["intent"]})
    {:hold, :unknown}
  end

  defp init_target(dir) do
    git(dir, ~w(init -q -b integration))
    git(dir, ~w(commit -q --allow-empty -m base))
    git(dir, ~w(rev-parse HEAD))
  end

  defp fixture_commit(dir, base, name) do
    git(dir, ["switch", "--detach", base])
    File.write!(Path.join(dir, name), name)
    git(dir, ["add", name])
    git(dir, ["commit", "-m", "Add #{name}"])
    git(dir, ~w(rev-parse HEAD))
  end

  defp wire_row(id, commit, path, priority, dependencies \\ []) do
    %{"id" => id, "commit" => commit, "paths" => [path], "dependencies" => dependencies, "priority" => priority}
  end

  defp with_speculation_fault(config, :unavailable_progress, receiver) do
    put_in(config, [:settings, :runner], fn _, _, _ ->
      send(receiver, {:speculation_fault, :unavailable_progress, self()})
      {:error, :unknown}
    end)
  end

  defp with_speculation_fault(config, :lost_base_commit, receiver) do
    put_in(config, [:candidate_ref, :commit], fn _, _ ->
      send(receiver, {:speculation_fault, :lost_base_commit, self()})
      exit(:connection_lost)
    end)
  end

  defp with_speculation_fault(config, fault, receiver) do
    command = if fault == :forged_claim, do: "progress_speculation_claim", else: "progress_speculation_plan"
    respond = config.command_runner

    Map.put(config, :command_runner, fn
      plan, ^command, args ->
        send(receiver, {:speculation_fault, fault, self()})
        speculation_fault_reply(fault, respond, plan, command, args)

      plan, operation, args ->
        respond.(plan, operation, args)
    end)
  end

  defp speculation_fault_reply(:malformed_projection, respond, plan, command, args) do
    {:ok, %{"eligible" => [row]} = reply} = respond.(plan, command, args)
    {:ok, Map.put(reply, "eligible", [Map.delete(row, "dependencies")])}
  end

  defp speculation_fault_reply(:lost_plan_worker, _, _, _, _) do
    receive do
      :cancel -> {:hold, :unknown}
    after
      3_000 -> {:hold, :unknown}
    end
  end

  defp speculation_fault_reply(:forged_claim, _, _, _, args) do
    forged = put_in(args, ["candidate", "tree"], @tree)
    response(forged, %{"status" => "dispatch"})
  end

  defp assert_runtime_hold(reason) do
    loop = runtime_loop()
    wait_for_tick(loop, 120)
    assert %{last_result: {:held, ^reason}} = DeliveryLoop.status(loop)
  end

  defp runtime_loop, do: :global.whereis_name({DeliveryLoop, @repo, @target})

  defp wait_for_tick(_, 0), do: flunk("stale tick did not finish")

  defp wait_for_tick(loop, attempts) do
    if DeliveryLoop.status(loop).in_flight do
      Process.sleep(10)
      wait_for_tick(loop, attempts - 1)
    else
      :ok
    end
  end

  defp prepare_local_git(dir) do
    git(dir, ~w(init -q -b integration))
    git(dir, ~w(config user.email symphony@example.com))
    git(dir, ["config", "user.name", "Symphony"])
    git(dir, ~w(commit -q --allow-empty -m base))
    base = git(dir, ~w(rev-parse HEAD))
    git(dir, ~w(switch -q -c worker))
    File.write!(Path.join(dir, "one.txt"), "worker")
    git(dir, ~w(add one.txt))
    git(dir, ~w(commit -q -m worker))
    original = git(dir, ~w(rev-parse HEAD))
    {:ok, old} = BatchCandidate.prepare(dir, base, [original], @settings.identity)
    git(dir, ~w(switch -q integration))
    File.write!(Path.join(dir, "baseline.txt"), "target")
    git(dir, ~w(add baseline.txt))
    git(dir, ~w(commit -q -m target))
    {old, git(dir, ~w(rev-parse HEAD)), original}
  end

  defp wire_candidate(candidate), do: candidate |> Map.drop([:changesets]) |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

  defp wire_candidate(candidate, keys), do: candidate |> Map.take(keys) |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

  defp merged_rest(args, old, landed) do
    "GET" = Enum.at(args, 10)

    case List.last(args) do
      @pr_path ->
        json(%{
          "number" => 7,
          "state" => "closed",
          "draft" => false,
          "merged" => true,
          "merge_commit_sha" => landed,
          "user" => %{"id" => 42},
          "base" => %{"ref" => @target, "sha" => old.base, "repo" => %{"full_name" => @repo}},
          "head" => %{"ref" => "#{@namespace}/#{old.head}", "sha" => old.head, "repo" => %{"full_name" => @repo}}
        })

      "/repos/#{@repo}/git/commits/" <> ^landed ->
        json(%{"sha" => landed, "tree" => %{"sha" => old.tree}, "parents" => [%{"sha" => old.base}, %{"sha" => old.head}]})

      _ ->
        stale_rest(args, old, landed)
    end
  end

  defp stale_rest(args, old, target) do
    "GET" = Enum.at(args, 10)

    payload =
      case List.last(args) do
        @pr_path ->
          %{
            "number" => 7,
            "state" => "open",
            "draft" => Map.get(old, :draft, true),
            "merged" => false,
            "user" => %{"id" => 42},
            "base" => %{"ref" => @target, "sha" => old.base, "repo" => %{"full_name" => @repo}},
            "head" => %{"ref" => "#{@namespace}/#{old.head}", "sha" => old.head, "repo" => %{"full_name" => @repo}}
          }

        "/repos/#{@repo}/git/commits/" <> head when head == old.head ->
          %{"sha" => old.head, "tree" => %{"sha" => old.tree}}

        @branch_path ->
          %{"name" => @target, "commit" => %{"sha" => target}}
      end

    {:ok, Jason.encode!(payload)}
  end

  defp git(dir, args) do
    opts = ["-C", dir, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false"]

    env =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "GIT_"))
      |> Map.new(&{&1, nil})
      |> Map.merge(%{"GIT_CONFIG_NOSYSTEM" => "1", "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_ALLOW_PROTOCOL" => ""})

    assert {output, 0} = System.cmd("git", opts ++ args, env: env, stderr_to_stdout: true)
    String.trim(output)
  end

  defp setup_config(dir, respond) do
    %{
      enabled: true,
      settings: @settings,
      command: %{operations: @ops},
      command_runner: fn _, operation, args -> respond.(operation, args) end,
      delivery: %{mode: :batch_pr, batch_size: 6},
      interval_ms: 30_000,
      draft_journal: Path.join(dir, "draft.dets"),
      merge_journal: Path.join(dir, "merge.dets"),
      candidate_ref: %{
        base: fn _, _ -> flunk() end,
        commit: fn _, _ -> flunk() end,
        read_ref: fn _, _ -> flunk() end,
        claim: fn _ -> flunk() end,
        create_ref: fn _ -> flunk() end
      }
    }
  end

  defp response(args, extra), do: {:ok, Map.merge(args, extra)}

  defp rest(@pr_path) do
    json(%{
      "number" => 7,
      "state" => "closed",
      "draft" => false,
      "merged" => true,
      "merge_commit_sha" => @merged,
      "user" => %{"id" => 42},
      "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
      "head" => %{"ref" => "#{@namespace}/#{@head}", "sha" => @head, "repo" => %{"full_name" => @repo}}
    })
  end

  defp rest(@merge_path), do: json(%{"sha" => @merged, "tree" => %{"sha" => @tree}, "parents" => [%{"sha" => @base}, %{"sha" => @head}]})
  defp rest(@head_path), do: json(%{"sha" => @head, "tree" => %{"sha" => @tree}})
  defp rest(@branch_path), do: json(%{"name" => @target, "commit" => %{"sha" => @merged}})
  defp json(payload), do: {:ok, Jason.encode!(payload)}
end
