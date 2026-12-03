defmodule SymphonyElixir.OperatorDeliveryAdaptersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.OperatorDeliveryAdapters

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
          %{"status" => "unknown"},
          %{"status" => "failed", "routes" => [nil]},
          %{"status" => "failed", "routes" => [%{"id" => "", "commit" => @change, "kind" => "fails_alone"}]},
          %{"status" => "failed", "routes" => [%{"id" => "issue", "commit" => @other, "kind" => "fails_alone"}]}
        ] do
      a = adapters(fn _, json -> response(json, details) end)
      assert @withdrawn == a.validate.(@scope, @candidate)
    end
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
