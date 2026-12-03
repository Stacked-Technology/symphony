defmodule SymphonyElixir.OperatorDeliveryRuntimeTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{BatchCandidate, DeliveryLoop, OperatorDeliveryRuntime, ReleaseMergeJournal}
  alias SymphonyElixir.GitHub.OperatorPublication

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
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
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
