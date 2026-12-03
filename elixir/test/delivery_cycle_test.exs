defmodule SymphonyElixir.DeliveryCycleTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{BatchIsolation, DeliveryCycle}

  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @commit_a String.duplicate("d", 40)
  @commit_b String.duplicate("e", 40)
  @scope %{repository: "example/project", target: "integration"}
  @settings %{mode: :local_first, scope: @scope, batch_size: 2}
  @snapshot Map.merge(@scope, %{base: @base, head: @head, tree: @tree})
  @receipt %{snapshot: @snapshot, outcome: :passed, key: "check-1"}
  @a %{id: "a", commit: @commit_a, paths: ["one"], dependencies: [], priority: 1}
  @b %{id: "b", commit: @commit_b, paths: ["two"], dependencies: ["a"], priority: 8}
  @candidate %{base: @base, tree: @tree, head: @head, changesets: [@commit_a, @commit_b]}
  @state %{base: @base, eligible: [@b, @a], completed: MapSet.new()}
  @url "https://example.invalid/pull/1"

  test "traditional mode is untouched; invalid settings cannot reach an adapter" do
    assert :disabled = DeliveryCycle.tick(%{mode: :traditional_pr}, nil)
    assert {:held, :invalid_settings} = DeliveryCycle.tick(nil, nil)
    assert {:held, :invalid_settings} = DeliveryCycle.tick(%{@settings | batch_size: 33}, %{})
    assert {:held, :invalid_settings} = DeliveryCycle.tick(%{@settings | scope: %{@scope | target: ""}}, %{})
    assert {:held, :invalid_settings} = DeliveryCycle.tick(@settings, %{})
  end

  test "runs one exact planned batch and claims only after a matching validation receipt" do
    assert {:published, @url} = DeliveryCycle.tick(@settings, adapters())
    assert_received {:load, @scope, 128}
    assert_received {:prepare, @scope, @base, [@commit_a, @commit_b]}
    assert_received {:validate, @scope, @candidate}
    assert_received {:claim, @scope, %{id: id, validation_key: "check-1", candidate: @candidate}}
    assert_received {:publish, @scope, %{id: ^id}}
    assert_received {:finish, @scope, %{id: ^id}, {:accepted, @url}}
    refute_received {:publish, _, _}
    refute_received {:reconcile, _, _}
  end

  test "a direct tick leaves deferred speculation to the supervised owner" do
    predecessor = %{base: @base, head: @head, tree: @tree}
    deferred = {:speculative, predecessor, fn -> flunk("fetched a projection without an owner") end}

    callbacks =
      adapters(load: deferred)
      |> Map.put(:validate_speculative, fn _, _ -> flunk("dispatched without an owner") end)

    assert {:waiting, :predecessor} = DeliveryCycle.tick(@settings, callbacks)
  end

  test "malformed ready inventory and window metadata never reach preparation" do
    assert {:held, :invalid_inventory} =
             DeliveryCycle.tick(@settings, adapters(load: {:ready, %{@state | completed: ["a"]}}))

    window = %{max_wait_ms: 1_000, budget: 4, default_cost: %{validation: 1, conflict: 1}, component_costs: %{}}
    callbacks = Map.put(adapters(), :integration_window, window)
    assert {:held, :invalid_integration_window} = DeliveryCycle.tick(@settings, callbacks)
    refute_received {:prepare, _, _, _}
    refute_received {:claim, _, _}
  end

  test "speculation guards leave the predecessor pending without preparing or claiming work" do
    summary = projected_summary()
    predecessor = %{base: @base, head: @head, tree: @tree}
    project = fn -> flunk("projection fetched without a speculative validator") end

    for load <- [{:speculative, predecessor, project}, {:speculative, summary}] do
      assert {:held, :speculation_unverified} = DeliveryCycle.tick(@settings, adapters(load: load))
    end

    for {update, expected} <- [
          {%{available_slots: 0}, {:waiting, :no_slots}},
          {%{base_tree: @base}, {:held, :speculation_unverified}},
          {%{completed: ["a"]}, {:held, :invalid_inventory}},
          {%{eligible: [@b]}, :idle}
        ] do
      callbacks =
        adapters(load: {:speculative, Map.merge(summary, update)})
        |> Map.put(:validate_speculative, fn _, _ -> flunk("validated an ineligible projection") end)

      assert ^expected = DeliveryCycle.tick(@settings, callbacks)
    end

    refute_received {:prepare, _, _, _}
    refute_received {:claim, _, _}
  end

  test "a speculative pass for the wrong tree cannot be used as evidence" do
    candidate = %{@candidate | base: @head, head: String.duplicate("f", 40)}
    receipt = %{outcome: :passed, key: "speculative-proof", snapshot: Map.put(isolated_snapshot(candidate), :tree, @base)}
    test = self()

    callbacks =
      adapters(load: {:speculative, projected_summary()}, prepare: {:ok, candidate})
      |> Map.put(:validate_speculative, fn @scope, ^candidate ->
        send(test, :checked_projection)
        {:ok, receipt}
      end)

    assert {:held, :speculative_validation_unconfirmed} = DeliveryCycle.tick(@settings, callbacks, fn _ -> true end)
    assert_received :checked_projection
    refute_received {:claim, _, _}
    refute_received {:publish, _, _}
  end

  test "a lost response is reconciled read-only and never re-published on the next tick" do
    assert {:held, :publication_unconfirmed} = DeliveryCycle.tick(@settings, adapters(publish: :unknown))
    assert_received {:prepare, @scope, @base, [@commit_a, @commit_b]}
    assert_received {:claim, @scope, intent}
    assert_received {:publish, @scope, ^intent}
    refute_received {:finish, _, _, _}

    assert {:published, @url} = DeliveryCycle.tick(@settings, adapters(load: {:pending, intent}))
    assert_received {:reconcile, @scope, ^intent}
    refute_received {:publish, _, _}

    invalid_schedule = %{integration_window: false, validate_speculative: fn -> :ok end}
    assert {:published, @url} = DeliveryCycle.tick(@settings, Map.merge(adapters(load: {:pending, intent}), invalid_schedule))
    assert_received {:reconcile, @scope, ^intent}
    refute_received {:publish, _, _}

    assert {:held, :invalid_integration_window} = DeliveryCycle.tick(@settings, Map.merge(adapters(), invalid_schedule))
    refute_received {:prepare, _, _, _}

    assert {:held, :pending_intent_unverified} =
             DeliveryCycle.tick(@settings, adapters(load: {:pending, %{intent | id: @base}}))

    assert {:held, :pending_intent_unverified} = DeliveryCycle.tick(@settings, adapters(load: {:pending, nil}))
  end

  test "an existing exact claim is read-only; new evidence cannot mint another write" do
    assert {:held, :publication_unconfirmed} = DeliveryCycle.tick(@settings, adapters(publish: :unknown))
    assert_received {:claim, @scope, existing}
    assert_received {:publish, @scope, ^existing}

    assert {:published, @url} =
             DeliveryCycle.tick(
               @settings,
               adapters(claim: {:existing, existing}, validate: {:ok, %{@receipt | key: "check-2"}})
             )

    assert_received {:reconcile, @scope, ^existing}
    refute_received {:publish, _, _}

    assert {:held, :claim_unconfirmed} =
             DeliveryCycle.tick(@settings, adapters(claim: {:existing, %{existing | id: @base}}))
  end

  test "records conclusive exclusions without claiming or publishing" do
    routes = [%{id: "b", commit: @commit_b, kind: :interaction, log_ref: "artifact-1"}]
    assert :failures_recorded = DeliveryCycle.tick(@settings, adapters(validate: {:failed, routes}))
    assert_received {:record, @scope, @candidate, ^routes}

    for wrong <- [
          [%{id: "b", commit: @commit_a, kind: :fails_alone}],
          [%{id: "b", commit: @commit_b, kind: :unknown}],
          routes ++ routes
        ] do
      assert {:held, :failure_routing_unconfirmed} = DeliveryCycle.tick(@settings, adapters(validate: {:failed, wrong}))
    end

    assert {:held, :failure_routing_unconfirmed} =
             DeliveryCycle.tick(@settings, adapters(validate: {:failed, routes}, record: {:error, :unavailable}))

    refute_received {:claim, _, _}
    refute_received {:publish, _, _}
  end

  test "target drift and refusal are explicit; unreadable evidence holds" do
    for verdict <- [:stale, :rejected] do
      assert ^verdict = DeliveryCycle.tick(@settings, adapters(publish: verdict))
      assert_received {:finish, @scope, _, ^verdict}
    end

    for args <- [
          [finish: {:error, :unavailable}],
          [publish: :stale, finish: {:error, :unavailable}],
          [publish: {:accepted, ""}]
        ] do
      assert {:held, :publication_unconfirmed} = DeliveryCycle.tick(@settings, adapters(args))
    end
  end

  test "unavailable inventory, preparation, validation and store do not reach publication" do
    assert :idle = DeliveryCycle.tick(@settings, adapters(load: {:ready, %{@state | eligible: []}}))

    for {options, reason} <- [
          {[load: {:error, :unavailable}], :state_unavailable},
          {[load: {:ready, %{}}], :invalid_inventory},
          {[load: {:ready, %{@state | base: "old"}}], :invalid_inventory},
          {[load: {:ready, %{@state | eligible: [@a, @a]}}], :invalid_inventory},
          {[prepare: {:error, :conflict}], :candidate_unverified},
          {[prepare: {:ok, %{@candidate | tree: "not-an-object"}}], :candidate_unverified},
          {[prepare: {:ok, Map.delete(@candidate, :head)}], :candidate_unverified},
          {[validate: {:error, :unavailable}], :validation_unconfirmed},
          {[validate: {:ok, %{@receipt | snapshot: %{@snapshot | base: @tree}}}], :validation_unconfirmed},
          {[validate: {:ok, %{@receipt | key: ""}}], :validation_unconfirmed},
          {[claim: {:error, :unavailable}], :claim_unconfirmed}
        ] do
      assert {:held, ^reason} = DeliveryCycle.tick(@settings, adapters(options))
    end

    refute_received {:publish, _, _}
  end

  test "isolates a known failing combined candidate without retesting it, then publishes only the fresh passing subset" do
    assert {:published, @url} = DeliveryCycle.tick(@settings, isolated_adapters())
    assert_received {:probe, :probe, %{changesets: [@commit_a]}}
    assert_received {:probe, :probe, %{changesets: [@commit_b]}}
    assert_received {:probe, :final, %{base: @base, changesets: [@commit_a]} = retained}
    assert_received {:routed, @scope, @candidate, [route]}

    assert route == %{
             kind: :fails_alone,
             submission: %{changeset: "b", issue_id: "issue-b", worker_id: "worker-b"},
             with_changesets: [],
             log_ref: "receipt-1"
           }

    assert_received {:claim, @scope, %{candidate: ^retained, validation_key: "final-check"} = intent}
    assert_received {:publish, @scope, ^intent}
    refute_received {:probe, _, _}
    refute_received {:publish, _, _}
  end

  test "a prefix interaction does not blame passing changes and an unknown publication only reconciles" do
    isolated = isolated_adapters(result: :interaction, publish: :unknown)
    assert {:held, :publication_unconfirmed} = DeliveryCycle.tick(@settings, isolated)
    assert_received {:routed, @scope, @candidate, [%{kind: :interaction, with_changesets: ["a"]}]}
    assert_received {:publish, @scope, intent}
    assert {:published, @url} = DeliveryCycle.tick(@settings, %{isolated | load: fn _, _ -> {:pending, intent} end})
    assert_received {:reconcile, @scope, ^intent}
    refute_received {:publish, _, _}
  end

  test "all isolated failures route without claiming a publication" do
    assert :failures_recorded = DeliveryCycle.tick(@settings, isolated_adapters(result: :all_fail))
    assert_received {:routed, @scope, @candidate, routes}
    assert Enum.map(routes, & &1.submission.changeset) == ["a", "b"]
    refute_received {:claim, _, _}
    refute_received {:publish, _, _}

    assert {:held, :failure_routing_unconfirmed} =
             DeliveryCycle.tick(@settings, isolated_adapters(result: :all_fail, record: {:error, :unavailable}))
  end

  test "unproven isolation and exhausted budget never blame a worker" do
    isolated = isolated_adapters()
    assert {:held, :isolation_unverified} = DeliveryCycle.tick(@settings, Map.delete(isolated, :failure_isolation))
    invalid = %{isolated | failure_isolation: :not_configured}
    assert {:held, :invalid_settings} = DeliveryCycle.tick(@settings, invalid)

    for {overrides, reason} <- [
          {[original: %{@snapshot | tree: @base}], :isolation_unverified},
          {[evidence: [], dependencies: ["a"]], :isolation_unverified},
          {[evidence: :bad], :isolation_unverified},
          {[evidence: [%{changeset: "a"}, %{changeset: "alien"}]], :isolation_unverified},
          {[budget: 3], :isolation_unverified},
          {[result: :failed_snapshot_drift], :isolation_unverified},
          {[result: :pass_snapshot_drift], :isolation_unverified},
          {[result: :unknown], :isolation_unverified},
          {[preparation: :unavailable], :isolation_unverified}
        ] do
      assert {:held, ^reason} = DeliveryCycle.tick(@settings, isolated_adapters(overrides))
    end

    refute_received {:routed, _, _, _}
    refute_received {:claim, _, _}
    refute_received {:publish, _, _}
  end

  @tag :tmp_dir
  test "dependency isolation without grouped support does not try individual probes", %{tmp_dir: dir} do
    callbacks = isolated_adapters(dependencies: ["a"])

    with_legacy_isolation(dir, fn ->
      assert {:held, :isolation_unverified} = DeliveryCycle.tick(@settings, callbacks)
      refute_received {:probe, _, _}
      refute_received {:routed, _, _}
      refute_received {:claim, _, _}
    end)
  end

  test "failure of the fresh final combined check or durable route blocks subset publication" do
    for overrides <- [[final: :bad], [final: :invalid_receipt], [record: {:error, :unavailable}]] do
      assert {:held, :isolated_publication_unverified} = DeliveryCycle.tick(@settings, isolated_adapters(overrides))
    end

    refute_received {:claim, _, _}
    refute_received {:publish, _, _}
  end

  defp with_legacy_isolation(dir, run) do
    assert Code.ensure_loaded?(BatchIsolation)

    if function_exported?(BatchIsolation, :run, 4) do
      {BatchIsolation, original, beam} = :code.get_object_code(BatchIsolation)
      # Preserve the real counters from tests that ran before the code swap.
      compiled? = :code.which(BatchIsolation) == :cover_compiled
      counts = String.to_charlist(Path.join(dir, "isolation.coverdata"))
      if compiled?, do: assert(:cover.export(counts, BatchIsolation) == :ok)

      legacy = legacy_isolation_beam()
      assert :code.soft_purge(BatchIsolation)
      assert {:module, BatchIsolation} = :code.load_binary(BatchIsolation, ~c"legacy_isolation", legacy)

      try do
        run.()
      after
        assert :code.soft_purge(BatchIsolation)

        if compiled? do
          assert {:ok, BatchIsolation} = :cover.compile_beam(beam)
          assert :ok = :cover.import(counts)
        else
          assert {:module, BatchIsolation} = :code.load_binary(BatchIsolation, beam, original)
        end

        assert :code.soft_purge(BatchIsolation)
      end
    else
      run.()
    end
  end

  defp legacy_isolation_beam do
    arguments = List.duplicate({:var, 1, :_}, 3)

    {:ok, BatchIsolation, beam} =
      :compile.forms([
        {:attribute, 1, :module, BatchIsolation},
        {:attribute, 1, :export, [run: 3]},
        {:function, 1, :run, 3, [{:clause, 1, arguments, [], [{:atom, 1, :unexpected_independent_isolation}]}]}
      ])

    beam
  end

  defp projected_summary do
    actual = %{head: @base, tree: @commit_a}
    target = %{head: @head, tree: @tree}

    Map.merge(@state, %{
      base: target.head,
      base_tree: target.tree,
      actual_base: actual,
      predecessor: %{base: actual, candidate: target},
      available_slots: 1
    })
  end

  defp isolated_adapters(opts \\ []) do
    receiver = self()
    deps = Keyword.get(opts, :dependencies, [])
    state = %{@state | eligible: [@a, %{@b | dependencies: deps, priority: 0}]}
    evidence = [%{changeset: "a", issue_id: "issue-a", worker_id: "worker-a"}, %{changeset: "b", issue_id: "issue-b", worker_id: "worker-b"}]

    isolation = %{
      max_validations: Keyword.get(opts, :budget, 10),
      evidence: fn @scope, @candidate -> {:ok, Keyword.get(opts, :evidence, evidence), %{"log-1" => "receipt-1"}} end,
      validate: fn @scope, candidate, purpose ->
        send(receiver, {:probe, purpose, candidate})
        isolation_result(purpose, candidate, opts)
      end,
      record: fn scope, original, routes ->
        send(receiver, {:routed, scope, original, routes})
        Keyword.get(opts, :record, :ok)
      end
    }

    adapters(opts)
    |> Map.merge(%{
      load: fn _, _ -> {:ready, state} end,
      prepare: fn @scope, @base, commits -> isolated_candidate(commits, opts) end,
      validate: fn @scope, @candidate ->
        {:isolate, %{snapshot: Keyword.get(opts, :original, @snapshot), outcome: :failed, log_ref: "log-1"}}
      end,
      failure_isolation: isolation
    })
  end

  defp isolated_candidate([@commit_a, @commit_b], _opts), do: {:ok, @candidate}

  defp isolated_candidate([commit], opts) do
    if Keyword.has_key?(opts, :preparation) do
      {:error, :unavailable}
    else
      {:ok, %{@candidate | head: commit, changesets: [commit]}}
    end
  end

  defp isolation_result(:final, candidate, opts) do
    case Keyword.get(opts, :final) do
      :bad -> {:error, :not_available}
      :invalid_receipt -> {:ok, :bad}
      _ -> {:ok, %{snapshot: isolated_snapshot(candidate), outcome: :passed, key: "final-check"}}
    end
  end

  defp isolation_result(:probe, candidate, opts) do
    snapshot = isolated_snapshot(candidate)

    case {Keyword.get(opts, :result), candidate.changesets} do
      {:unknown, _} -> {:error, :not_available}
      {:failed_snapshot_drift, _} -> {:failed, %{snapshot: @snapshot, outcome: :failed, log_ref: "log-1"}}
      {:pass_snapshot_drift, _} -> {:ok, %{snapshot: @snapshot, outcome: :passed, key: "drifted"}}
      {:all_fail, _} -> {:failed, %{snapshot: snapshot, outcome: :failed, log_ref: "log-1"}}
      {nil, [@commit_b]} -> {:failed, %{snapshot: snapshot, outcome: :failed, log_ref: "log-1"}}
      _ -> {:ok, %{snapshot: snapshot, outcome: :passed, key: "probe-check"}}
    end
  end

  defp isolated_snapshot(candidate), do: Map.merge(@scope, Map.take(candidate, [:base, :head, :tree]))

  defp adapters(opts \\ []) do
    receiver = self()

    %{
      load: fn scope, limit -> report(receiver, {:load, scope, limit}, opts, :load, {:ready, @state}) end,
      prepare: fn scope, base, list ->
        report(receiver, {:prepare, scope, base, list}, opts, :prepare, {:ok, @candidate})
      end,
      validate: fn scope, candidate ->
        report(receiver, {:validate, scope, candidate}, opts, :validate, {:ok, @receipt})
      end,
      record_failures: fn scope, candidate, routes ->
        report(receiver, {:record, scope, candidate, routes}, opts, :record, :ok)
      end,
      claim: fn scope, intent -> report(receiver, {:claim, scope, intent}, opts, :claim, :claimed) end,
      publish: fn scope, intent -> report(receiver, {:publish, scope, intent}, opts, :publish, {:accepted, @url}) end,
      reconcile: fn scope, intent ->
        report(receiver, {:reconcile, scope, intent}, opts, :reconcile, {:accepted, @url})
      end,
      finish: fn scope, intent, verdict ->
        report(receiver, {:finish, scope, intent, verdict}, opts, :finish, :ok)
      end
    }
  end

  defp report(receiver, event, opts, key, default) do
    send(receiver, event)
    Keyword.get(opts, key, default)
  end
end
