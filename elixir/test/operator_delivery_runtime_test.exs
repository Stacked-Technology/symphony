defmodule SymphonyElixir.OperatorDeliveryRuntimeTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{DeliveryLoop, OperatorDeliveryRuntime, ReleaseMergeJournal}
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

  test "only exact checked merged evidence triggers durable completion, no new inventory", %{tmp_dir: dir} do
    test = self()

    for verdict <- [:finished, :forged, :missing] do
      config =
        setup_config(dir, fn
          "progress_next", args ->
            # Model a prior actual write's durable claim before observing its
            # exact merged result. No local fixture path makes the merge call.
            intent = Map.put(@candidate, :mode, :merge)
            _claim = ReleaseMergeJournal.claim(ReleaseMergeJournal, intent)
            response(args, %{"status" => "ready", "candidate" => @wire})

          operation, %{"candidate" => @wire} = args when operation in ["progress_admission", "progress_review"] ->
            if operation == "progress_admission",
              do: response(args, %{"status" => "passed", "evidence" => "run"}),
              else: response(args, %{"status" => "approved", "evidence" => "review"})

          "progress_policy", %{"candidate" => @wire, "action" => "merge", "proof" => proof} = args ->
            assert proof["admission_evidence"] == "run"
            response(Map.delete(args, "proof"), %{"status" => "allow"})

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

  defp setup_config(dir, respond) do
    %{
      enabled: true,
      settings: @settings,
      command: %{operations: @ops},
      command_runner: fn %{operations: @ops}, operation, args -> respond.(operation, args) end,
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
