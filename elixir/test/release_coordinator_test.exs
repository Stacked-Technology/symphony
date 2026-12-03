defmodule SymphonyElixir.ReleaseCoordinatorTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ReleaseCoordinator

  @candidate %{repository: "example/synthetic", target: "main", base: String.duplicate("a", 40), head: String.duplicate("b", 40)}
  @tree String.duplicate("c", 40)
  @snapshot Map.put(@candidate, :tree, @tree)
  @key "synthetic-admission-key"
  @receipt %{key: @key, candidate: @candidate, outcome: :passed, attempt: "synthetic-run", evidence: "synthetic-receipt"}

  defmodule FakePublisher do
    @behaviour ReleaseCoordinator.Publisher

    @impl true
    def current_snapshot(provider, candidate) do
      Agent.get(provider, fn state ->
        send(state.test, {:inspect_candidate, candidate})
        state.observation
      end)
    end

    @impl true
    def publish(provider, request) do
      Agent.get_and_update(provider, fn state ->
        send(state.test, {:publish_request, request})
        accept_request(state, request)
      end)
    end

    defp accept_request(%{current: current} = state, %{snapshot: snapshot}) when current != snapshot, do: {{:error, :stale}, state}
    defp accept_request(%{protected: true} = state, _request), do: {{:error, :rejected}, state}

    defp accept_request(state, %{idempotency_key: key}) do
      case Map.fetch(state.proposals, key) do
        {:ok, reference} ->
          {{:ok, reference}, state}

        :error ->
          reference = "synthetic-proposal/#{map_size(state.proposals) + 1}"
          result = if state.lose_reply, do: {:error, :unknown}, else: {:ok, reference}
          {result, %{state | proposals: Map.put(state.proposals, key, reference)}}
      end
    end
  end

  setup do
    test = self()

    provider =
      start_supervised!(
        {Agent,
         fn ->
           %{
             test: test,
             observation: {:ok, @snapshot},
             current: @snapshot,
             validation: {:passed, @receipt},
             proposals: %{},
             protected: false,
             lose_reply: false
           }
         end}
      )

    opts = [
      repository: @candidate.repository,
      target: @candidate.target,
      read_validation: fn key ->
        send(test, {:validation_lookup, key})
        Agent.get(provider, & &1.validation)
      end,
      publisher: {FakePublisher, provider}
    ]

    coordinator = start_supervised!({ReleaseCoordinator, opts})
    %{coordinator: coordinator, provider: provider, opts: opts}
  end

  test "requires explicit trusted options and omits them from process status", %{coordinator: coordinator, opts: opts} do
    spec = Supervisor.child_spec({ReleaseCoordinator, Keyword.delete(opts, :publisher)}, id: :missing_publisher)
    assert {:error, {:invalid_release_options, _}} = start_supervised(spec)

    assert {:status, ^coordinator, _module, status} = :sys.get_status(coordinator)
    refute inspect(status) =~ @candidate.repository
  end

  test "requests publication with the exact snapshot and trusted receipt", %{coordinator: coordinator, provider: provider} do
    assert publish(coordinator) == {:ok, "synthetic-proposal/1"}
    assert_received {:validation_lookup, @key}
    assert_received {:inspect_candidate, @candidate}
    assert_received {:publish_request, %{idempotency_key: key, snapshot: @snapshot, validation: @receipt}}
    assert key =~ ~r/\A[0-9a-f]{64}\z/
    refute_received {:publish_request, _}
    assert Agent.get(provider, & &1.proposals) == %{key => "synthetic-proposal/1"}
  end

  test "after an ambiguous response, restarting and revalidating preserves the publication key", %{coordinator: coordinator, provider: provider, opts: opts} do
    Agent.update(provider, &%{&1 | lose_reply: true})
    assert publish(coordinator) == {:error, :unknown}
    assert_received {:publish_request, %{idempotency_key: key}}
    refute_received {:publish_request, _}
    assert Agent.get(provider, & &1.proposals) == %{key => "synthetic-proposal/1"}

    stop_supervised!(ReleaseCoordinator)
    new_receipt = %{@receipt | attempt: "synthetic-run-2", evidence: "synthetic-receipt-2"}
    Agent.update(provider, &%{&1 | validation: {:passed, new_receipt}})
    restarted = start_supervised!({ReleaseCoordinator, opts})

    assert publish(restarted) == {:ok, "synthetic-proposal/1"}
    assert_received {:publish_request, %{idempotency_key: ^key, snapshot: @snapshot, validation: ^new_receipt}}
    refute_received {:publish_request, _}
    assert Agent.get(provider, & &1.proposals) == %{key => "synthetic-proposal/1"}
  end

  test "rejects inputs outside the configured scope and abbreviated object IDs", %{coordinator: coordinator} do
    for candidate <- [%{@candidate | repository: "example/other"}, %{@candidate | target: "other"}] do
      assert ReleaseCoordinator.publish(coordinator, @key, candidate, @tree) == {:error, :scope_mismatch}
    end

    for candidate <- [%{@candidate | base: "main"}, %{@candidate | head: "abc123"}, Map.put(@candidate, :extra, true)] do
      assert ReleaseCoordinator.publish(coordinator, @key, candidate, @tree) == {:error, :invalid_candidate}
    end

    assert ReleaseCoordinator.publish(coordinator, @key, @candidate, "abc123") == {:error, :invalid_candidate}
    refute_received {:validation_lookup, _}
    refute_received {:inspect_candidate, _}
    refute_received {:publish_request, _}
  end

  test "requires a successful receipt for the exact candidate and lookup key", %{coordinator: coordinator, provider: provider} do
    for status <- [
          :unknown,
          :waiting,
          :stale,
          :failed,
          @receipt,
          {:passed, %{@receipt | key: "other"}},
          {:passed, %{@receipt | outcome: :failed}},
          {:passed, %{@receipt | attempt: ""}},
          {:passed, %{@receipt | evidence: ""}},
          {:passed, Map.delete(@receipt, :evidence)}
        ] do
      Agent.update(provider, &%{&1 | validation: status})
      assert publish(coordinator) == {:error, :validation_unconfirmed}
    end

    for {field, value} <- [repository: "example/other", target: "other", base: @tree, head: @tree] do
      mismatched_receipt = %{@receipt | candidate: Map.replace!(@candidate, field, value)}
      Agent.update(provider, &%{&1 | validation: {:passed, mismatched_receipt}})
      assert publish(coordinator) == {:error, :validation_unconfirmed}
    end

    refute_received {:inspect_candidate, _}
    refute_received {:publish_request, _}
  end

  test "fails closed when the trusted validation reader exits", %{opts: opts} do
    opts = Keyword.put(opts, :read_validation, fn _key -> exit(:synthetic_timeout) end)
    coordinator = start_supervised!(Supervisor.child_spec({ReleaseCoordinator, opts}, id: :unavailable_validation))

    assert publish(coordinator) == {:error, :validation_unconfirmed}
    refute_received {:inspect_candidate, _}
    refute_received {:publish_request, _}
  end

  test "requires an exact and current repository observation", %{coordinator: coordinator, provider: provider} do
    for {field, value} <- [repository: "example/other", target: "other", base: @tree, head: @tree, tree: @candidate.base] do
      observation = {:ok, Map.replace!(@snapshot, field, value)}
      Agent.update(provider, &%{&1 | observation: observation})
      assert publish(coordinator) == {:error, :candidate_mismatch}
    end

    for reason <- [:stale, :rejected, :unknown] do
      Agent.update(provider, &%{&1 | observation: {:error, reason}})
      assert publish(coordinator) == {:error, reason}
    end

    Agent.update(provider, &%{&1 | observation: {:ok, nil}})
    assert publish(coordinator) == {:error, :unknown}

    refute_received {:publish_request, _}
    assert Agent.get(provider, & &1.proposals) == %{}
  end

  test "leaves the observation-to-publication race and protection decision to the publisher", %{coordinator: coordinator, provider: provider} do
    Agent.update(provider, &%{&1 | current: %{@snapshot | base: @tree}})
    assert publish(coordinator) == {:error, :stale}
    assert_received {:publish_request, %{snapshot: @snapshot}}
    refute_received {:publish_request, _}

    Agent.update(provider, &%{&1 | current: @snapshot, protected: true})
    assert publish(coordinator) == {:error, :rejected}
    assert_received {:publish_request, %{snapshot: @snapshot}}
    refute_received {:publish_request, _}
    assert Agent.get(provider, & &1.proposals) == %{}
  end

  defp publish(coordinator), do: ReleaseCoordinator.publish(coordinator, @key, @candidate, @tree)
end
