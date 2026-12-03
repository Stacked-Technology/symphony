defmodule SymphonyElixir.BatchFailureRoutingTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.BatchFailureRouting
  alias SymphonyElixir.BatchIsolation

  @a %{changeset: "a", issue_id: "issue-1", worker_id: "worker-1"}
  @b %{changeset: "b", issue_id: "issue-2", worker_id: "worker-2"}
  @c %{changeset: "c", issue_id: "issue-3", worker_id: "worker-1"}
  @d %{changeset: "d", issue_id: "issue-4", worker_id: "worker-3"}
  @logs %{"check-1" => "artifact-1", "check-2" => "artifact-2"}

  test "routes exact exclusions and only releases the revalidated retained list" do
    validator = fn ids ->
      cond do
        "b" in ids -> {:error, {:log_ref, "check-1"}}
        "a" in ids and "c" in ids -> {:error, {:log_ref, "check-2"}}
        true -> :ok
      end
    end

    result = BatchIsolation.run(["a", "b", "c", "d"], validator, 24)

    assert {:ok,
            %{
              release: ["a", "d"],
              hold: nil,
              unresolved: [],
              routes: [
                %{submission: routed_b, kind: :fails_alone, with_changesets: [], log_ref: "artifact-1"},
                %{submission: @c, kind: :interaction, with_changesets: ["a"], log_ref: "artifact-2"}
              ]
            }} = BatchFailureRouting.route([@a, Map.put(@b, :internal, "must-not-route"), @c, @d], result, @logs)

    assert routed_b == @b
  end

  test "does not release when no changesets pass or leak arbitrary log payloads" do
    for reason <- [
          "raw output",
          {:log_ref, "unregistered"},
          {:log_ref, "unsafe"},
          {:log_ref, "oversized"},
          {:log_ref, "bad/key"}
        ] do
      logs =
        Map.merge(@logs, %{
          "unsafe" => "https://example.invalid",
          "oversized" => String.duplicate("a", 161),
          "bad/key" => "artifact-3"
        })

      result = BatchIsolation.run(["a"], fn _ -> {:error, reason} end, 8)

      assert {:ok,
              %{
                release: nil,
                unresolved: [],
                hold: %{kind: :no_passing_changesets, log_ref: nil},
                routes: [%{submission: @a, kind: :fails_alone, log_ref: nil}]
              }} = BatchFailureRouting.route([@a], result, logs)
    end
  end

  test "holds all without attributing blame when validation is incomplete or inconclusive" do
    for {result, kind, log} <- [
          {{:error, {:budget_exhausted, 1}}, :budget_exhausted, nil},
          {{:error, {:validation_unavailable, {:log_ref, "check-1"}, 1}}, :validation_unavailable, "artifact-1"},
          {{:error, {:invalid_validation_result, 1}}, :invalid_validation_result, nil},
          {{:error, {:final_validation_failed, {:log_ref, "check-2"}, 3}}, :final_validation_failed, "artifact-2"}
        ] do
      assert {:ok, %{release: nil, routes: [], unresolved: ["a", "b"], hold: %{kind: ^kind, log_ref: ^log}}} =
               BatchFailureRouting.route([@a, @b], result, @logs)
    end
  end

  test "routes dependency group failures as shared evidence and never attributes a member alone" do
    deps = %{"c" => ["a"]}
    submissions = [@a, @b, @c, @d]
    validate = fn ids -> if "c" in ids, do: {:error, {:log_ref, "probe-key"}}, else: :ok end
    result = BatchIsolation.run(["a", "b", "c", "d"], validate, 12, deps)
    logs = fn "probe-key" -> "routable-id" end

    assert {:ok, %{release: ["b", "d"], routes: [a, c]}} =
             BatchFailureRouting.route(submissions, result, logs, deps)

    for {route, member, related} <- [{a, @a, "c"}, {c, @c, "a"}] do
      assert route == %{
               submission: member,
               kind: :dependency_group,
               dependency_group: ["a", "c"],
               with_changesets: [related],
               log_ref: "routable-id"
             }
    end

    assert {:error, :invalid_routing_input} = BatchFailureRouting.route(submissions, result, logs, %{})
  end

  test "preserves passing prerequisites and reports the exact interleaved interaction" do
    deps = %{"c" => ["a"]}

    validate = fn ids ->
      if "b" in ids and "c" in ids, do: {:error, {:log_ref, "new-probe"}}, else: :ok
    end

    result = BatchIsolation.run(["a", "b", "c", "d"], validate, 16, deps)

    assert {:ok, %{release: ["a", "c", "d"], routes: [route]}} =
             BatchFailureRouting.route([@a, @b, @c, @d], result, fn _ -> "https://invalid/raw-log" end, deps)

    assert route == %{submission: @b, kind: :interaction, with_changesets: ["a", "c"], log_ref: nil}
  end

  test "rejects unverified dependency metadata before resolving any diagnostic" do
    submissions = [@a, @b]
    result = BatchIsolation.run(["a", "b"], fn _ -> {:error, {:log_ref, "diagnostic"}} end, 7, %{})

    lookup = fn key ->
      send(self(), {:lookup, key})
      nil
    end

    for dependencies <- [[:invalid], %{"b" => ["unselected"]}] do
      assert BatchFailureRouting.route(submissions, result, lookup, dependencies) == {:error, :invalid_routing_input}
    end

    refute_received {:lookup, _}
  end

  test "a resolver error does not discard the confirmed result or disclose its payload" do
    result =
      BatchIsolation.run(
        ["a", "b"],
        fn ids ->
          if "b" in ids, do: {:error, {:log_ref, "failed-check"}}, else: :ok
        end,
        7
      )

    resolver = fn key ->
      send(self(), {:lookup, key})
      throw({:registry_unavailable, "private details"})
    end

    assert {:ok, %{release: ["a"], routes: [route]}} = BatchFailureRouting.route([@a, @b], result, resolver)
    assert route == %{submission: @b, kind: :fails_alone, with_changesets: [], log_ref: nil}
    assert_received {:lookup, "failed-check"}
  end

  test "rejects incomplete, fabricated, duplicate, or reordered identity evidence" do
    for {submissions, result, logs} <- [
          {[], :invalid, @logs},
          {[@a, @a], :invalid, @logs},
          {[@a | :invalid], :invalid, @logs},
          {[@a, %{changeset: "b"}], :invalid, @logs},
          {[@a, %{@b | worker_id: "worker/invalid"}], :invalid, @logs},
          {[@a], :invalid, @logs},
          {[@a], :invalid, nil},
          {[@a, @b], {:ok, %{changesets: ["a"], excluded: [], validations: 2}}, @logs},
          {[@a, @b], {:ok, %{changesets: ["a", "a", "b"], excluded: [], validations: 2}}, @logs},
          {[@a, @b], {:ok, %{changesets: ["a"], excluded: ["unbound"], validations: 2}}, @logs},
          {[@a, @b], {:ok, %{changesets: ["a"], excluded: [{"other", {:fails_alone, nil}}], validations: 2}}, @logs},
          {[@a, @b], {:ok, %{changesets: ["a"], excluded: false, validations: 2}}, @logs},
          {[@a, @b], {:ok, %{changesets: ["b", "a"], excluded: [], validations: 2}}, @logs},
          {[@a, @b], {:ok, %{changesets: ["a"], excluded: [{"b", {:interaction, ["z"], nil}}], validations: 2}}, @logs}
        ] do
      assert {:error, :invalid_routing_input} = BatchFailureRouting.route(submissions, result, logs)
    end
  end
end
