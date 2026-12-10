defmodule SymphonyElixir.OperatorDeliveryAdaptersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{
    ChangesetStore,
    DeliveryCycle,
    ExecutionRegistry,
    OperatorDeliveryAdapters,
    ValidationLeases,
    ValidationReceiptStore
  }

  @repo "example/project"
  @target "delivery/integration"
  @namespace "ops/draft"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @change String.duplicate("d", 40)
  @other String.duplicate("e", 40)
  @candidate %{base: @base, head: @head, tree: @tree, changesets: [@change]}
  @scope %{repository: @repo, target: @target}
  @identity %{name: "Symphony", email: "symphony@example.com", timestamp: 1_800_000_000}
  @settings %{
    repository: @repo,
    target: @target,
    candidate_namespace: @namespace,
    actor_id: 42,
    gh_path: "/fake/gh",
    checkout: "/fake/repo",
    identity: @identity
  }
  @operations ~w(delivery_load delivery_validate delivery_failure delivery_claim delivery_reconcile delivery_finish)
  @plan %{operations: @operations}
  @projection_operation "delivery_load_speculative"
  @wire_scope %{"repository" => @repo, "target" => @target}
  @window %{max_wait_ms: 30_000, budget: 20, default_cost: %{validation: 2, conflict: 3}, component_costs: %{}}
  @pull "https://github.com/#{@repo}/pull/7"
  @ref "refs/heads/#{@namespace}/#{@head}"
  @withdrawn {:error, :unverified}
  @id :crypto.hash(:sha256, :erlang.term_to_binary({:delivery_cycle_v1, @repo, @target, @base, @head, @tree, [@change]}, [:deterministic]))
      |> Base.encode16(case: :lower)
  @intent %{candidate: @candidate, id: @id, validation_key: "proof"}
  @json_intent Jason.decode!(Jason.encode!(@intent))
  @change_row %{"id" => "issue", "commit" => @change, "paths" => ["one.txt"], "dependencies" => ["prereq"], "priority" => 1}
  @draft %{status: :awaiting_admission, number: 7, url: @pull, draft: true, target_head: @base}
  @snapshot Map.merge(@scope, Map.delete(@candidate, :changesets))

  test "load, exact validation and durable intent lifecycle decode only bounded typed envelopes" do
    a =
      adapters(fn
        "delivery_load", json ->
          assert json["limit"] == 128
          response(Map.delete(json, "limit"), %{"status" => "ready", "base" => @base, "eligible" => [@change_row], "completed" => ["prereq"]})

        "delivery_validate", json ->
          response(json, %{"status" => "passed", "key" => "proof"})

        "delivery_claim", json ->
          assert json["intent"] == @json_intent
          response(json, %{"status" => "claimed"})

        "delivery_finish", json ->
          assert json["intent"] == @json_intent
          response(json, %{"status" => "finished"})
      end)

    assert {:ready, %{base: @base, eligible: [%{id: "issue", commit: @change}], completed: done}} = a.load.(@scope, 128)
    assert MapSet.member?(done, "prereq")
    assert {:ok, %{snapshot: @snapshot, outcome: :passed, key: "proof"}} = a.validate.(@scope, @candidate)
    assert :claimed == a.claim.(@scope, @intent)
    assert :ok == a.finish.(@scope, @intent, {:accepted, @pull})
    assert :ok == a.finish.(@scope, @intent, :stale)
    assert :ok == a.finish.(@scope, @intent, :rejected)
    assert @withdrawn == a.finish.(@scope, @intent, {:accepted, "https://wrong.example/pull/7"})
    assert @withdrawn == a.finish.(@scope, @intent, {:accepted, @pull <> "/extra"})
    assert @withdrawn == a.finish.(@scope, @intent, :unknown)
  end

  test "reports only known launcher diagnostics through the delivery cycle" do
    settings = %{mode: :local_first, scope: @scope, batch_size: 2}
    known = adapters(fn "delivery_load", _ -> {:error, {:launcher_unverified, :launcher_guard_rejected}} end)
    unknown = adapters(fn "delivery_load", _ -> {:error, {:launcher_unverified, "/private/source"}} end)
    assert DeliveryCycle.tick(settings, known) == {:held, {:launcher_unverified, :launcher_guard_rejected}}
    assert DeliveryCycle.tick(settings, unknown) == {:held, :state_unavailable}
  end

  test "failure recording and pending resumption are bound to original candidate and intent" do
    for kind <- ["fails_alone", "interaction"] do
      route = %{"id" => "issue", "commit" => @change, "kind" => kind}

      a =
        adapters(fn
          "delivery_load", json ->
            response(Map.delete(json, "limit"), %{"status" => "pending", "intent" => @json_intent})

          "delivery_validate", json ->
            response(json, %{"status" => "failed", "routes" => [route]})

          "delivery_failure", json ->
            assert json["routes"] == [route]
            response(json, %{"status" => "recorded"})

          "delivery_claim", json ->
            response(json, %{"status" => "existing"})
        end)

      assert {:pending, @intent} = a.load.(@scope, 1)
      assert {:failed, [decoded]} = a.validate.(@scope, @candidate)
      assert decoded.kind in [:fails_alone, :interaction]
      assert :ok == a.record_failures.(@scope, @candidate, [decoded])
      assert {:existing, @intent} = a.claim.(@scope, @intent)
      assert @withdrawn == a.record_failures.(@scope, @candidate, [%{decoded | commit: @other}])
      assert @withdrawn == a.record_failures.(@scope, @candidate, [%{decoded | kind: :forged}])
      assert @withdrawn == a.record_failures.(@scope, @candidate, [])
    end
  end

  test "publication checks exact draft identity and classifies definite staleness" do
    test = self()

    for {publication, result} <- [
          {{:ok, %{candidate_ref: @ref, pull_request: @draft}}, {:accepted, @pull}},
          {{:ok, %{candidate_ref: @ref, pull_request: %{@draft | url: @pull <> "01"}}}, :unknown},
          {{:ok, %{candidate_ref: @ref, pull_request: %{@draft | draft: false}}}, :unknown},
          {{:ok, %{candidate_ref: "refs/heads/other", pull_request: @draft}}, :unknown},
          {{:error, :stale_base}, :stale},
          {{:error, :stale_target}, :stale},
          {{:error, :unknown}, :unknown}
        ] do
      publisher =
        spawn(fn ->
          receive do
            {:"$gen_call", from, {:publish, candidate}} ->
              send(test, {:publish, candidate})
              GenServer.reply(from, publication)
          end
        end)

      a = adapters(fn _, _ -> flunk() end, %{publication: publisher})
      assert result == a.publish.(@scope, @intent)
      assert_received {:publish, @snapshot}
      assert :unknown == a.publish.(%{@scope | target: "main"}, @intent)
    end
  end

  test "reconciliation independently requires a current exact draft, and never publishes" do
    owner = self()

    read = fn _, args, _ ->
      assert Enum.at(args, 10) == "GET"
      send(owner, {:read, List.last(args)})
      github(List.last(args))
    end

    a =
      adapters(
        fn "delivery_reconcile", json ->
          response(json, %{"status" => "found", "number" => 7, "candidate_ref" => @ref})
        end,
        %{runner: read}
      )

    assert {:accepted, @pull} == a.reconcile.(@scope, @intent)
    assert_received {:read, "/repos/example/project/pulls/7"}
    refute_received {:"$gen_call", _, _}

    stale =
      adapters(
        fn _, json ->
          response(json, %{"status" => "found", "number" => 7, "candidate_ref" => "bad/ref"})
        end,
        %{runner: read}
      )

    assert :unknown == stale.reconcile.(@scope, @intent)
    assert :unknown == a.reconcile.(@scope, %{@intent | id: @head})
  end

  test "forged scope, inventory, validation, claim or finish cannot progress" do
    bad = adapters(fn _, _ -> throw(:unavailable) end)

    assert @withdrawn == bad.load.(@scope, 128)
    assert @withdrawn == bad.load.(@scope, 0)
    assert @withdrawn == bad.load.(%{@scope | target: "main"}, 128)
    assert @withdrawn == bad.load.(nil, 128)
    assert @withdrawn == bad.validate.(@scope, @candidate)
    assert @withdrawn == bad.validate.(@scope, nil)
    assert @withdrawn == bad.validate.(@scope, %{@candidate | head: @base})
    assert @withdrawn == bad.claim.(@scope, @intent)
    assert @withdrawn == bad.claim.(@scope, nil)
    assert @withdrawn == bad.claim.(@scope, %{@intent | id: @head})
    assert @withdrawn == bad.finish.(@scope, @intent, :stale)

    for reply <- [
          %{"status" => "pending", "intent" => nil},
          %{"status" => "pending", "intent" => %{@json_intent | "id" => @head}},
          %{"status" => "pending", "intent" => %{@json_intent | "candidate" => nil}},
          %{"status" => "ready", "eligible" => nil, "completed" => [], "base" => @base},
          %{"status" => "ready", "eligible" => [nil], "completed" => [], "base" => @base},
          %{"status" => "ready", "eligible" => [%{@change_row | "paths" => nil}], "completed" => [], "base" => @base},
          %{"status" => "ready", "eligible" => [%{@change_row | "commit" => "bad"}], "completed" => [], "base" => @base}
        ] do
      a = adapters(fn _, json -> response(Map.delete(json, "limit"), reply) end)
      assert @withdrawn == a.load.(@scope, 128)
    end

    wrong_scope = adapters(fn _, args -> response(args, %{"scope" => %{"repository" => "other/project"}}) end)
    assert @withdrawn == wrong_scope.load.(@scope, 128)

    for details <- [
          %{"status" => "passed", "key" => ""},
          %{"status" => "passed", "key" => "symphony-speculative:v1:" <> @head},
          %{"status" => "unknown"},
          %{"status" => "failed", "routes" => [nil]},
          %{"status" => "failed", "routes" => [%{"id" => "", "commit" => @change, "kind" => "fails_alone"}]},
          %{"status" => "failed", "routes" => [%{"id" => "issue", "commit" => @other, "kind" => "fails_alone"}]}
        ] do
      a = adapters(fn _, json -> response(json, details) end)
      assert @withdrawn == a.validate.(@scope, @candidate)
    end
  end

  test "requires an explicit window policy and well-formed scheduling fields from the exact launcher scope" do
    invalid = {:error, :invalid_delivery_adapter_settings}
    settings = Map.put(@settings, :publication, self())
    assert invalid == OperatorDeliveryAdapters.build(Map.put(settings, :integration_window, %{@window | budget: -1}), @plan)
    assert invalid == OperatorDeliveryAdapters.build(Map.put(settings, :integration_window, :missing_policy), @plan)
    assert invalid == OperatorDeliveryAdapters.build(Map.put(settings, :speculative_validation, true), @plan)

    for make_reply <- [
          &Map.delete(&1, "available_slots"),
          &Map.put(&1, "available_slots", -1),
          &put_in(&1["scope"]["target"], "other"),
          &update_in(&1["eligible"], fn [row] -> [Map.delete(row, "urgent")] end),
          &update_in(&1["eligible"], fn [row] -> [Map.put(row, "urgent", "true")] end),
          &update_in(&1["eligible"], fn [row] -> [Map.update!(row, "queued_at_ms", fn time -> time + 1 end)] end),
          &update_in(&1["eligible"], fn [row] -> [Map.put(row, "components", ["app", "app"])] end)
        ] do
      callbacks =
        adapters(
          fn "delivery_load", %{"scope" => @wire_scope, "limit" => 128, "now_ms" => clock} ->
            {:ok, make_reply.(ready(@base, [scheduled_row(@change_row, clock)]))}
          end,
          %{integration_window: @window}
        )

      assert callbacks.integration_window == @window
      assert @withdrawn == callbacks.load.(@scope, 128)
      refute Map.has_key?(callbacks, :validate_speculative)
    end

    legacy = adapters(fn "delivery_load", _ -> {:ok, ready(@base, [scheduled_row(@change_row, 0)])} end)
    assert @withdrawn == legacy.load.(@scope, 128)
    refute Map.has_key?(legacy, :integration_window)
  end

  @tag :tmp_dir
  test "attaches trusted window fields only to durable admitted rows in the changeset store", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    bare = Path.join(root, "intake.git")
    [commit] = fixture.retained.changesets
    base = fixture.retained.base
    ref = "refs/heads/" <> @target
    git(fixture.repo, ["update-ref", ref, base])
    git(fixture.repo, ["update-ref", "refs/heads/worker-fixture", commit])
    git(root, ["clone", "--bare", fixture.repo, bare])
    {:ok, store} = ChangesetStore.open(bare, @repo)
    {:ok, key} = ChangesetStore.intake(store, %{target: ref, base: base, head: commit, worker: "attempt"})

    config = Map.merge(managed_config(fixture), %{changeset_inventory: store, integration_window: @window})
    plan = %{operations: List.delete(@operations, "delivery_validate")}

    runner = fn ^plan, "delivery_load", %{"scope" => @wire_scope, "limit" => 128, "now_ms" => now} ->
      row = %{"id" => "admitted", "key" => key, "priority" => 2, "dependencies" => []}

      result =
        ready(base, [])
        |> Map.delete("eligible")
        |> Map.merge(%{"admitted" => [scheduled_row(row, now)], "excluded" => []})

      {:ok, result}
    end

    assert {:ok, callbacks} = OperatorDeliveryAdapters.build(config, plan, runner)
    assert {:ready, %{base: ^base, available_slots: 1, eligible: [admitted]}} = callbacks.load.(@scope, 128)
    assert %{id: "admitted", commit: ^commit, paths: ["app/other"], queued_at_ms: now, urgent: true, components: ["app"]} = admitted
    assert now <= System.monotonic_time(:millisecond)
  end

  @tag :tmp_dir
  test "the guarded launcher projects an exact pending predecessor and managed validation delivers advisory evidence", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    pending = Map.put(exact(fixture.retained), :number, 7)
    projection = projection_fixture(fixture, pending)
    config = speculative_config(fixture, root)
    launcher = launcher_fixture(root)
    plan = launcher.plan

    assert {:error, :invalid_delivery_adapter_settings} =
             OperatorDeliveryAdapters.build(config, %{plan | operations: List.delete(plan.operations, @projection_operation)})

    assert {:ok, callbacks} = OperatorDeliveryAdapters.build(config, plan)
    [admitted] = fixture.retained.changesets
    queued = %{@change_row | "commit" => admitted, "dependencies" => []}
    write_launcher_response(launcher, "delivery_load", ready(pending.base, [scheduled_row(queued, System.monotonic_time(:millisecond))]))
    assert {:ready, %{base: actual, available_slots: 1, eligible: [%{urgent: true}]}} = callbacks.load.(@scope, 128)
    assert actual == pending.base
    assert %{"scope" => @wire_scope, "limit" => 128, "now_ms" => normal_clock} = read_launcher_request(launcher, "delivery_load")
    assert is_integer(normal_clock)

    write_launcher_response(launcher, @projection_operation, projection)
    assert {:speculative, summary} = callbacks.load_speculative.(@scope, 128, pending)

    assert %{
             "scope" => @wire_scope,
             "limit" => 128,
             "now_ms" => clock,
             "predecessor" => %{"base" => sent_base, "head" => sent_head, "tree" => sent_tree}
           } = read_launcher_request(launcher, @projection_operation)

    assert {sent_base, sent_head, sent_tree} == {pending.base, pending.head, pending.tree}
    assert is_integer(clock)
    assert summary.base == pending.head and summary.base_tree == pending.tree
    assert summary.actual_base.head == pending.base
    assert summary.predecessor.candidate == %{head: pending.head, tree: pending.tree}
    assert [%{commit: projected_commit, urgent: true}] = summary.eligible
    assert {:ok, candidate} = callbacks.prepare.(@scope, summary.base, [projected_commit])

    assert {:ok, %{key: advisory, snapshot: snapshot, release_evidence: false, outcome: :passed}} =
             callbacks.validate_speculative.(@scope, candidate)

    assert snapshot == exact(candidate)
    assert "symphony-speculative:v1:" <> _ = advisory
    assert_receive {:archived, %{purpose: :speculative, release_evidence: false} = speculative_archive}
    assert %{key: ^advisory, outcome: :passed, artifacts: artifacts} = speculative_archive
    digest = artifacts["bundle"]
    store = fixture.settings.receipt_store
    assert {:ok, "projected"} = ValidationReceiptStore.read_artifact(store, digest)

    intent = intent_for(candidate, speculative_archive.key)
    assert @withdrawn == callbacks.claim.(@scope, intent)
    assert :unknown == callbacks.publish.(@scope, intent)
    assert :unknown == callbacks.reconcile.(@scope, intent)
    assert @withdrawn == callbacks.finish.(@scope, intent, :stale)
    refute_received {:"$gen_call", _, _}

    pending_json = Jason.decode!(Jason.encode!(intent))
    write_launcher_response(launcher, "delivery_load", %{"scope" => @wire_scope, "status" => "pending", "intent" => pending_json})
    assert @withdrawn == callbacks.load.(@scope, 128)

    assert @withdrawn == callbacks.validate_speculative.(@scope, candidate)
    refute_received {:archived, _}

    assert {:ok, %{key: normal, outcome: :passed}} = callbacks.validate.(@scope, candidate)
    assert_receive {:archived, %{key: ^normal, outcome: :passed, artifacts: ^artifacts} = normal_archive}
    refute Map.has_key?(normal_archive, :purpose)
    assert normal != advisory
    assert {:ok, %{key: ^normal, outcome: :passed}} = callbacks.validate.(@scope, candidate)
    refute_received {:archived, _}
    assert [_cache] = File.ls!(config.managed_validation.settings.tool_cache.root)
  end

  @tag :tmp_dir
  test "rejects unverified projections and keeps speculative envelopes out of normal admission", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    pending = exact(fixture.retained)
    projection = projection_fixture(fixture, pending)

    config = managed_config(fixture) |> Map.put(:speculative_validation, true)
    plan = %{operations: [@projection_operation | List.delete(@operations, "delivery_validate")]}

    without_window =
      update_in(projection["eligible"], fn rows ->
        Enum.map(rows, &Map.take(&1, Map.keys(@change_row)))
      end)

    for reply <- [
          put_in(without_window["scope"]["repository"], "other/project"),
          Map.put(without_window, "actual_base", %{"head" => pending.base}),
          put_in(without_window["actual_base"]["tree"], @tree),
          without_window |> put_in(["actual_base", "tree"], @tree) |> put_in(["predecessor", "base", "tree"], @tree),
          put_in(without_window["predecessor"]["candidate"]["head"], @head),
          Map.put(without_window, "base_tree", @tree),
          Map.put(without_window, "available_slots", -1),
          Map.put(without_window, "status", "ready"),
          Map.put(without_window, "eligible", [@change_row, @change_row])
        ] do
      assert {:ok, callbacks} = OperatorDeliveryAdapters.build(config, plan, fn _, _, _ -> {:ok, reply} end)
      assert @withdrawn == callbacks.load_speculative.(@scope, 1, pending)
    end

    assert {:ok, callbacks} = OperatorDeliveryAdapters.build(config, plan, fn _, _, _ -> {:ok, without_window} end)
    assert {:speculative, %{base: base, available_slots: 1}} = callbacks.load_speculative.(@scope, 128, pending)
    assert base == pending.head
    assert @withdrawn == callbacks.load.(@scope, 128)
    assert @withdrawn == callbacks.load_speculative.(@scope, 0, pending)
    assert @withdrawn == callbacks.load_speculative.(@scope, 128, %{pending | target: "other"})
    assert @withdrawn == callbacks.load_speculative.(@scope, 128, %{pending | head: pending.base})
    assert @withdrawn == callbacks.validate_speculative.(@scope, fixture.failed)
    assert_receive {:archived, %{purpose: :speculative, release_evidence: false, outcome: :failed}}
  end

  @tag :tmp_dir
  test "real candidate preparation uses the configured local Git checkout", %{tmp_dir: root} do
    git(root, ~w(init -q))
    git(root, ~w(config user.email symphony@example.com))
    git(root, ["config", "user.name", "Symphony"])
    git(root, ~w(commit -q --allow-empty -m base))
    base = git(root, ~w(rev-parse HEAD))
    File.write!(Path.join(root, "change"), "hello")
    git(root, ~w(add change))
    git(root, ~w(commit -q -m change))
    change = git(root, ~w(rev-parse HEAD))

    a = adapters(fn _, _ -> flunk() end, %{checkout: root})
    assert {:ok, %{base: ^base, changesets: [^change], head: candidate}} = a.prepare.(@scope, base, [change])
    assert git(root, ["rev-parse", candidate <> "^2"]) == change
    assert git(root, ~w(rev-parse HEAD)) == change
    assert @withdrawn == a.prepare.(@scope, base, [])

    almost_no_time = adapters(fn _, _ -> flunk() end, %{checkout: root, prepare_timeout_ms: 1})
    assert @withdrawn == almost_no_time.prepare.(@scope, base, [change])

    parent = self()

    tracer =
      spawn(fn ->
        receive do
          {:trace, ^parent, :spawn, child, _} -> Process.exit(child, :kill)
        end
      end)

    :erlang.trace(self(), true, [:procs, {:tracer, tracer}])

    try do
      assert @withdrawn == a.prepare.(@scope, base, [change])
    after
      :erlang.trace(self(), false, [:procs])
    end
  end

  test "invalid settings cannot build callbacks" do
    invalid = {:error, :invalid_delivery_adapter_settings}
    assert invalid == OperatorDeliveryAdapters.build(@settings, @plan)
    assert invalid == OperatorDeliveryAdapters.build(%{}, %{})
    assert invalid == OperatorDeliveryAdapters.build(%{}, @plan)
    assert invalid == OperatorDeliveryAdapters.build(Map.put(@settings, :publication, self()), %{operations: []})
    assert invalid == OperatorDeliveryAdapters.build(Map.merge(@settings, %{publication: self(), identity: nil}), @plan)
  end

  @tag :tmp_dir
  test "managed validation executes exact combined and retained candidates on separate purpose leases", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    config = managed_config(fixture)
    callbacks = managed_adapters(config)
    {:ok, subset_validate} = OperatorDeliveryAdapters.isolation_validator(config)

    assert {:isolate, %{snapshot: failure, outcome: :failed, log_ref: nil}} =
             callbacks.validate.(@scope, fixture.combined)

    assert failure == exact(fixture.combined)
    assert_receive {:archived, %{lease: %{id: combined_owner}, outcome: :failed, evidence: evidence}}
    assert Map.take(fixture.combined, [:head, :tree]) == evidence.candidate
    assert evidence.exit_code == 1
    assert @withdrawn == callbacks.validate.(@scope, fixture.combined)

    assert {:failed, %{outcome: :failed, snapshot: failed_subset}} = subset_validate.(@scope, fixture.failed, :probe)
    assert failed_subset == exact(fixture.failed)
    assert_receive {:archived, %{outcome: :failed}}

    assert {:ok, %{snapshot: retained, key: probe_key, outcome: :passed}} =
             subset_validate.(@scope, fixture.retained, :probe)

    assert retained == exact(fixture.retained)
    assert_receive {:archived, %{lease: %{id: probe_owner}, key: ^probe_key, outcome: :passed}}

    assert {:ok, %{snapshot: ^retained, key: final_key, outcome: :passed}} =
             subset_validate.(@scope, fixture.retained, :final)

    assert_receive {:archived, %{lease: %{id: final_owner}, key: ^final_key, outcome: :passed}}
    assert probe_key != final_key
    assert length(Enum.uniq([combined_owner, probe_owner, final_owner])) == 3
    assert @withdrawn == subset_validate.(@scope, fixture.retained, :final)
    assert @withdrawn == subset_validate.(@scope, fixture.retained, :anything_else)
    refute_received {:archived, _}
  end

  @tag :tmp_dir
  test "delivery claims only after the complete affected deterministic plan passes on the exact candidate", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    candidate = fixture.retained
    [commit] = candidate.changesets
    settings = fixture.settings
    settings = put_in(settings.suites["verify"], %{components: ["app"], kind: :deterministic})
    {exe, _} = settings.launch.commands["check"]
    settings = put_in(settings.launch.commands["verify"], {exe, ["app/expect", "app/expect"]})

    config = put_in(managed_config(fixture).managed_validation.settings, settings)
    assert @withdrawn == managed_adapters(config).validate.(@scope, candidate)
    refute_received {:archived, _}

    builder = fn scope, exact ->
      {:ok, job} = fixture.builder.(scope, exact)
      {:ok, job |> Map.delete(:suite) |> Map.put(:suites, ["verify", "check"])}
    end

    config = put_in(config.managed_validation.job, builder)
    owner = self()
    row = %{id: "good", commit: commit, paths: ["app/other"], priority: 1, dependencies: []}

    adapters =
      config
      |> managed_adapters()
      |> Map.merge(%{
        load: fn @scope, _ -> {:ready, %{base: candidate.base, eligible: [row], completed: MapSet.new()}} end,
        claim: fn @scope, intent ->
          send(owner, {:claimed, intent})
          :claimed
        end,
        publish: fn @scope, %{candidate: ^candidate} -> {:accepted, @pull} end,
        finish: fn @scope, %{candidate: ^candidate}, {:accepted, @pull} -> :ok end
      })

    assert {:published, @pull} = DeliveryCycle.tick(%{mode: :local_first, scope: @scope, batch_size: 2}, adapters)

    assert_receive {:archived,
                    %{
                      key: key,
                      outcome: :passed,
                      evidence: %{
                        selected: ["check", "verify"],
                        suites: [
                          %{command_id: "check", exit_code: 0, candidate: first},
                          %{command_id: "verify", exit_code: 0, candidate: second}
                        ]
                      }
                    }}

    assert first == second
    assert first == Map.take(candidate, [:head, :tree])
    assert_receive {:claimed, %{candidate: ^candidate, validation_key: ^key}}

    changed =
      config
      |> put_in([:managed_validation, :settings, :launch, :commands, "verify"], {exe, ["app/actual", "app/actual"]})
      |> put_in([:managed_validation, :job], fn scope, exact ->
        {:ok, job} = builder.(scope, exact)
        {:ok, %{job | owner: job.owner <> "-changed-command"}}
      end)
      |> managed_adapters()

    assert {:ok, %{key: new_key, snapshot: snapshot}} = changed.validate.(@scope, candidate)
    assert snapshot == exact(candidate)
    assert_receive {:archived, %{outcome: :passed, key: ^new_key}}
    assert new_key != key
    refute_received {:archived, _}
  end

  @tag :tmp_dir
  test "managed delivery can reuse a verified artifact, while explicit and final fresh validation bypass reuse", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    config = managed_config(fixture)
    staging = Path.join(root, "export")
    File.mkdir!(staging)
    File.chmod!(staging, 0o700)
    program = ~s|{ printf "%s", $0 > (ENVIRON["SYMPHONY_VALIDATION_OUTPUT_DIR"] "/bundle") }|
    command = {fixture_tool(root, "awk"), [program, "app/actual"]}
    settings = fixture.settings
    settings = put_in(settings.launch.commands["check"], command)
    settings = Map.put(settings, :artifact_cache, %{staging_root: staging, outputs: ["bundle"]})
    runs = :atomics.new(1, [])

    builder = fn scope, candidate ->
      {:ok, job} = fixture.builder.(scope, candidate)
      attempt = :atomics.add_get(runs, 1, 1)
      {:ok, Map.merge(job, %{owner: job.owner <> "-" <> Integer.to_string(attempt), fresh: attempt == 3})}
    end

    config = %{config | managed_validation: %{settings: settings, job: builder}}
    callbacks = managed_adapters(config)
    candidate = fixture.retained

    assert {:ok, %{key: delivery_key} = first} = callbacks.validate.(@scope, candidate)
    assert_receive {:archived, %{outcome: :passed, key: ^delivery_key, artifacts: %{"bundle" => _}}}
    assert {:ok, ^first} = callbacks.validate.(@scope, candidate)
    assert @withdrawn == callbacks.validate.(@scope, candidate)
    refute_received {:archived, _}

    assert {:ok, validate_subset} = OperatorDeliveryAdapters.isolation_validator(config)
    assert {:ok, %{key: final_key}} = validate_subset.(@scope, candidate, :final)
    assert_receive {:archived, %{outcome: :passed, key: ^final_key, artifacts: %{"bundle" => _}}}
    assert final_key != delivery_key
    assert @withdrawn == validate_subset.(@scope, candidate, :final)
  end

  @tag :tmp_dir
  test "delivery cycle routes one real test failure and publishes only the freshly validated survivor", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    logs = Path.join(root, "private-logs")
    File.mkdir!(logs)
    File.chmod!(logs, 0o700)

    capture = fn reference, %{exit_code: 1}, output ->
      File.write(Path.join(logs, reference), output)
    end

    resolver = fn reference ->
      if File.regular?(Path.join(logs, reference)), do: "diagnostic-" <> reference
    end

    config = put_in(managed_config(fixture).managed_validation.settings.launch[:capture_log], capture)
    original = fixture.combined
    retained = fixture.retained
    [good, broken] = original.changesets
    owner = self()
    {:ok, validate_subset} = OperatorDeliveryAdapters.isolation_validator(config)

    changes = [
      %{id: "good", commit: good, paths: ["app/other"], priority: 1, dependencies: []},
      %{id: "broken", commit: broken, paths: ["app/actual"], priority: 0, dependencies: []}
    ]

    submissions = [
      %{changeset: "good", issue_id: "A-1", worker_id: "agent-one"},
      %{changeset: "broken", issue_id: "A-2", worker_id: "agent-two"}
    ]

    isolation = %{
      max_validations: 12,
      evidence: fn @scope, ^original -> {:ok, submissions, resolver} end,
      validate: validate_subset,
      record: fn @scope, ^original, routes ->
        send(owner, {:recorded, routes})
        :ok
      end
    }

    adapters =
      config
      |> managed_adapters()
      |> Map.merge(%{
        load: fn @scope, _ -> {:ready, %{base: original.base, eligible: changes, completed: MapSet.new()}} end,
        claim: fn @scope, intent ->
          send(owner, {:claimed, intent})
          :claimed
        end,
        publish: fn @scope, %{candidate: ^retained} -> {:accepted, @pull} end,
        finish: fn @scope, %{candidate: ^retained}, {:accepted, @pull} -> :ok end,
        failure_isolation: isolation
      })

    delivery = %{mode: :local_first, scope: @scope, batch_size: 2}
    assert {:published, @pull} = DeliveryCycle.tick(delivery, adapters)
    assert_receive {:recorded, [route]}
    assert route.kind == :fails_alone
    assert route.submission == Enum.at(submissions, 1)
    assert_receive {:archived, %{outcome: :failed, evidence: %{log_ref: original_log}}}
    assert_receive {:archived, %{outcome: :passed, key: probe_key}}
    assert_receive {:archived, %{outcome: :failed, evidence: %{log_ref: subset_log}}}
    assert route.log_ref == "diagnostic-" <> subset_log
    assert subset_log != original_log
    assert File.read!(Path.join(logs, subset_log)) != ""
    assert_receive {:archived, %{outcome: :passed, key: final_key}}
    assert_receive {:claimed, %{candidate: ^retained, validation_key: ^final_key}}
    assert final_key != probe_key
    refute_received {:claimed, _}
  end

  @tag :tmp_dir
  test "managed mode rejects unverified scope, snapshot, broadened policy and unknown outcomes", %{tmp_dir: root} do
    fixture = managed_fixture(root)
    config = managed_config(fixture)
    callbacks = managed_adapters(config)
    {:ok, job} = fixture.builder.(@scope, fixture.retained)

    assert @withdrawn == callbacks.validate.(%{@scope | target: "wrong"}, fixture.retained)
    assert @withdrawn == callbacks.validate.(@scope, %{fixture.retained | tree: "bad"})

    for replacement <- [
          fn _, _ -> :error end,
          fn _, _ -> throw(:unverified) end,
          fn _, _ -> {:ok, put_in(job.candidate.tree, @tree)} end,
          fn _, _ -> {:ok, put_in(job.validation_input.inputs, :forged)} end,
          fn _, _ -> {:ok, %{job | validation_input: Map.put(job.validation_input, :purpose, :speculative)}} end,
          fn _, _ -> {:ok, %{job | changed_paths: [".github/workflows/check.yml"]}} end
        ] do
      callbacks = config |> put_in([:managed_validation, :job], replacement) |> managed_adapters()
      assert @withdrawn == callbacks.validate.(@scope, fixture.retained)
    end

    extra = %{components: ["app"], kind: :security}
    broader = put_in(config, [:managed_validation, :settings, :suites, "security"], extra)
    assert @withdrawn == managed_adapters(broader).validate.(@scope, fixture.retained)
    untrusted_archive = put_in(config, [:managed_validation, :settings, :archive], fn _ -> :error end)
    assert @withdrawn == managed_adapters(untrusted_archive).validate.(@scope, fixture.retained)
    refute_received {:archived, _}

    invalid = {:error, :invalid_delivery_adapter_settings}
    assert invalid == OperatorDeliveryAdapters.isolation_validator(@settings)
    invalid_config = put_in(config, [:managed_validation, :settings], %{})
    assert invalid == OperatorDeliveryAdapters.isolation_validator(invalid_config)

    for bad <- [
          Map.put(config, :managed_validation, nil),
          put_in(config, [:managed_validation, :job], false),
          %{config | checkout: fixture.checkout},
          %{config | checkout: Path.dirname(fixture.checkout)},
          %{config | checkout: Path.join(fixture.checkout, "inside")}
        ] do
      assert invalid == OperatorDeliveryAdapters.build(bad, @plan)
    end
  end

  defp ready(base, rows) do
    %{"scope" => @wire_scope, "status" => "ready", "base" => base, "eligible" => rows, "completed" => [], "available_slots" => 1}
  end

  defp scheduled_row(row, clock) do
    Map.merge(row, %{"queued_at_ms" => clock, "urgent" => true, "components" => ["app"]})
  end

  defp projection_fixture(fixture, pending) do
    git(fixture.repo, ["checkout", "-q", "--detach", pending.head])
    File.write!(Path.join(fixture.repo, "app/actual"), "projected")
    git(fixture.repo, ~w(commit -qam projected))
    commit = git(fixture.repo, ~w(rev-parse HEAD))
    row = %{@change_row | "id" => "next", "commit" => commit, "paths" => ["app/actual"], "dependencies" => ["before"]}
    actual = %{"head" => pending.base, "tree" => git(fixture.repo, ["rev-parse", pending.base <> "^{tree}"])}
    target = %{"head" => pending.head, "tree" => pending.tree}
    clock = System.monotonic_time(:millisecond)

    Map.merge(ready(pending.head, [scheduled_row(row, clock)]), %{
      "status" => "speculative",
      "base_tree" => pending.tree,
      "actual_base" => actual,
      "predecessor" => %{"base" => actual, "candidate" => target},
      "completed" => ["before"]
    })
  end

  defp speculative_config(fixture, root) do
    staging = private_directory(root, "artifact-export")
    tools = private_directory(root, "tool-cache")
    program = ~s|{ if (ENVIRON["CCACHE_DIR"] == "") exit 2; printf "%s", $0 > (ENVIRON["SYMPHONY_VALIDATION_OUTPUT_DIR"] "/bundle") }|
    command = {fixture_tool(root, "awk"), [program, "app/actual"]}
    settings = fixture.settings
    settings = put_in(settings.launch.commands["check"], command)

    managed =
      Map.merge(settings, %{
        artifact_cache: %{staging_root: staging, outputs: ["bundle"]},
        tool_cache: %{root: tools, kind: :ccache}
      })

    attempts = :atomics.new(1, [])

    builder = fn scope, candidate ->
      {:ok, job} = fixture.builder.(scope, candidate)
      attempt = :atomics.add_get(attempts, 1, 1)
      {:ok, %{job | owner: job.owner <> "-" <> Integer.to_string(attempt)}}
    end

    fixture
    |> managed_config()
    |> Map.merge(%{integration_window: @window, speculative_validation: true})
    |> put_in([:managed_validation], %{settings: managed, job: builder})
  end

  defp launcher_fixture(root) do
    dir = private_directory(root, "launcher-fixture")
    launcher = Path.join(dir, "launch")

    File.write!(launcher, """
    #!/bin/sh
    IFS= read -r request || exit 1
    dir="${0%/*}"
    case "$1" in
      delivery_load|delivery_load_speculative)
        printf '%s\\n' "$request" > "$dir/$1.request"
        exec /bin/cat "$dir/$1.reply"
        ;;
      *) exit 1;;
    esac
    """)

    File.chmod!(launcher, 0o700)

    plan = %{
      launcher: launcher,
      owner_uid: File.stat!(launcher).uid,
      guard: fn ^launcher -> :ok end,
      operations: [@projection_operation | List.delete(@operations, "delivery_validate")],
      timeout_ms: 2_000,
      max_input_bytes: 65_536,
      max_output_bytes: 65_536
    }

    %{directory: dir, plan: plan}
  end

  defp write_launcher_response(launcher, operation, payload) do
    File.write!(Path.join(launcher.directory, operation <> ".reply"), Jason.encode!(payload))
  end

  defp read_launcher_request(launcher, operation) do
    launcher.directory |> Path.join(operation <> ".request") |> File.read!() |> Jason.decode!()
  end

  defp private_directory(root, name) do
    path = Path.join(root, name)
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    path
  end

  defp intent_for(candidate, key) do
    data = {:delivery_cycle_v1, @repo, @target, candidate.base, candidate.head, candidate.tree, candidate.changesets}
    id = :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic])) |> Base.encode16(case: :lower)
    %{id: id, candidate: candidate, validation_key: key}
  end

  defp managed_adapters(config) do
    plan = %{operations: List.delete(@operations, "delivery_validate")}
    {:ok, callbacks} = OperatorDeliveryAdapters.build(config, plan, fn _, _, _ -> flunk("external launcher invoked") end)
    callbacks
  end

  defp managed_config(fixture) do
    Map.merge(@settings, %{
      checkout: fixture.repo,
      publication: self(),
      managed_validation: %{settings: fixture.settings, job: fixture.builder}
    })
  end

  defp exact(candidate), do: Map.merge(@scope, Map.take(candidate, [:base, :head, :tree]))

  defp managed_fixture(root) do
    repo = Path.join(root, "source")
    checkout = Path.join(root, "validation")
    ledger_dir = Path.join(root, "ledger")
    File.mkdir!(repo)
    File.mkdir!(ledger_dir)
    File.chmod!(ledger_dir, 0o700)
    git(repo, ~w(init -q))
    git(repo, ~w(config user.email symphony@example.com))
    git(repo, ["config", "user.name", "Symphony"])
    File.mkdir!(Path.join(repo, "app"))
    File.write!(Path.join(repo, "app/actual"), "pass")
    File.write!(Path.join(repo, "app/expect"), "pass")
    git(repo, ~w(add app))
    git(repo, ~w(commit -qm base))
    base = git(repo, ~w(rev-parse HEAD))

    File.write!(Path.join(repo, "app/other"), "independent")
    git(repo, ~w(add app))
    git(repo, ~w(commit -qm independent))
    retained_change = git(repo, ~w(rev-parse HEAD))
    git(repo, ["checkout", "-q", "--detach", base])
    File.write!(Path.join(repo, "app/actual"), "fail")
    git(repo, ~w(commit -qam failing))
    failed_change = git(repo, ~w(rev-parse HEAD))
    a = adapters(fn _, _ -> flunk() end, %{checkout: repo})
    {:ok, combined} = a.prepare.(@scope, base, [retained_change, failed_change])
    {:ok, retained} = a.prepare.(@scope, base, [retained_change])
    {:ok, failed} = a.prepare.(@scope, base, [failed_change])
    git(repo, ["worktree", "add", "--detach", checkout, base])
    File.chmod!(checkout, 0o700)
    {settings, placement} = managed_settings(root, ledger_dir, checkout)
    builder = managed_builder(repo, checkout, placement)

    %{
      settings: settings,
      builder: builder,
      repo: repo,
      checkout: checkout,
      combined: combined,
      retained: retained,
      failed: failed
    }
  end

  defp managed_settings(root, ledger_dir, checkout) do
    verifier = fn
      %{proof: "trusted:" <> key, key: key} -> :ok
      _ -> {:error, :invalid}
    end

    owner = self()
    {:ok, store} = ValidationReceiptStore.open(ledger_dir, verifier)
    ledger = start_supervised!({ValidationLeases, {Path.join(ledger_dir, "validation.dets"), verifier}})
    placement = %{architecture: "arm64", isolation_pool: "isolated", slots: 1}

    settings = %{
      registry: managed_registry(placement),
      validation_leases: ledger,
      receipt_store: store,
      worker_id: "local",
      launch: %{
        checkout: checkout,
        owner_uid: File.stat!(checkout).uid,
        commands: %{"check" => {fixture_tool(root, "cmp"), ["app/actual", "app/expect"]}},
        snapshot: &local_snapshot/1,
        timeout_ms: 2_000,
        log_bytes: 512
      },
      archive: fn evidence ->
        send(owner, {:archived, evidence})

        if evidence.outcome == :passed,
          do: {:ok, Map.get(evidence, :artifacts, %{}), "trusted:" <> evidence.key},
          else: {:ok, :terminal}
      end,
      components: %{"app" => %{paths: ["app"], depends_on: []}},
      suites: %{"check" => %{components: ["app"], kind: :deterministic}},
      global_paths: []
    }

    {settings, placement}
  end

  defp managed_registry(placement) do
    state = start_supervised!({Agent, fn -> {0, %{}} end})
    worker = Map.merge(Map.delete(placement, :slots), %{id: "local", tier: :local, free_slots: 1, cost_score: 0, queue_depth: 0})

    opts = %{
      workers: [%{placement: worker, adapter: :local_validation}],
      clock: fn -> 100 end,
      stale_after_ms: 20,
      load: fn ->
        {revision, entries} = Agent.get(state, & &1)
        {:ok, revision, entries}
      end,
      compare_and_swap: fn revision, entries ->
        Agent.get_and_update(state, fn
          {^revision, _} -> {:ok, {revision + 1, entries}}
          existing -> {:unknown, existing}
        end)
      end
    }

    pid = start_supervised!({ExecutionRegistry, opts})
    :ok = ExecutionRegistry.heartbeat(pid, "local", :local_validation, 100, 1, 0)
    pid
  end

  defp fixture_tool(root, name) do
    executable = System.find_executable(name)

    case :os.type() do
      {:unix, :darwin} ->
        executable

      _ ->
        copy = Path.join(root, "trusted-" <> name)
        File.cp!(executable, copy)
        File.chmod!(copy, 0o700)
        copy
    end
  end

  defp local_snapshot(checkout) do
    head = git(checkout, ~w(rev-parse HEAD))
    tree = git(checkout, ["rev-parse", "HEAD^{tree}"])
    clean = git(checkout, ~w(status --porcelain --untracked-files=no)) == ""
    {:ok, %{head: head, tree: tree, tracked_clean: clean}}
  end

  defp managed_builder(repo, checkout, placement) do
    digest = String.duplicate("f", 64)

    fn @scope, candidate ->
      git(checkout, ["checkout", "-q", "--detach", candidate.head])
      paths = git(repo, ["diff", "--name-only", "--no-renames", candidate.base, candidate.head])
      paths = String.split(paths, "
", trim: true)

      {:ok,
       %{
         owner: "unit-" <> candidate.head,
         candidate: Map.take(candidate, [:head, :tree]),
         changed_paths: paths,
         suite: "check",
         placement: placement,
         validation_input: %{
           architecture: placement.architecture,
           inputs: %{"tracked-inputs" => digest},
           mode: :deterministic,
           toolchain: digest,
           environment: digest,
           policy: digest
         }
       }}
    end
  end

  defp adapters(respond, overrides \\ %{}) do
    config = @settings |> Map.put(:publication, self()) |> Map.merge(overrides)
    {:ok, callbacks} = OperatorDeliveryAdapters.build(config, @plan, fn @plan, op, body -> respond.(op, body) end)
    callbacks
  end

  defp response(request, extra), do: {:ok, Map.merge(request, extra)}

  defp github("/repos/example/project/pulls/7") do
    json(%{
      "number" => 7,
      "draft" => true,
      "state" => "open",
      "merged" => false,
      "user" => %{"id" => 42},
      "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
      "head" => %{"ref" => "#{@namespace}/#{@head}", "sha" => @head, "repo" => %{"full_name" => @repo}}
    })
  end

  defp github("/repos/example/project/git/commits/" <> @head), do: json(%{"sha" => @head, "tree" => %{"sha" => @tree}})
  defp github("/repos/example/project/branches/delivery%2Fintegration"), do: json(%{"name" => @target, "commit" => %{"sha" => @base}})
  defp json(value), do: {:ok, Jason.encode!(value)}

  defp git(cwd, args) do
    {value, 0} = System.cmd("git", ["-C", cwd | args], stderr_to_stdout: true)
    String.trim(value)
  end
end
