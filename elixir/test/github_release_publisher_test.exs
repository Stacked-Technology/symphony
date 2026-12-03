defmodule SymphonyElixir.GitHub.ReleasePublisherTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.ReleasePublisher
  alias SymphonyElixir.ReleaseCoordinator

  @repo "example/synthetic"
  @target "release/v1.2"
  @namespace "release/candidates"
  @actor 101
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @branch "#{@namespace}/#{@head}"
  @repo_path "/repos/#{@repo}"
  @base_path @repo_path <> "/branches/release%2Fv1.2"
  @head_path @repo_path <> "/branches/release%2Fcandidates%2F#{@head}"
  @commit_path @repo_path <> "/git/commits/#{@head}"
  @pulls @repo_path <> "/pulls"
  @ref "https://github.com/#{@repo}/pull/42"
  @candidate %{repository: @repo, target: @target, base: @base, head: @head}
  @snapshot Map.put(@candidate, :tree, @tree)
  @validation_key "synthetic-key"
  @receipt %{key: @validation_key, candidate: @candidate, outcome: :passed, attempt: "synthetic-attempt", evidence: "synthetic-evidence"}
  @intent {:release_publication, @repo, @target, @base, @head, @tree}
  @key :crypto.hash(:sha256, :erlang.term_to_binary(@intent)) |> Base.encode16(case: :lower)
  @request %{idempotency_key: @key, snapshot: @snapshot, validation: @receipt}
  @body "Symphony release #{@key}\n\nBase `#{@base}`\nHead `#{@head}`\nTree `#{@tree}`"

  defmodule FixtureTransport do
    @behaviour ReleasePublisher.Transport

    @impl true
    def with_frozen_refs(fixture, repo, refs, callback) do
      frozen? =
        Agent.get_and_update(fixture, fn state ->
          frozen? = state.guard == :frozen and {repo, refs} == state.scope
          {frozen?, %{state | reads: Map.merge(state.reads, state.on_guard), frozen?: frozen?}}
        end)

      if frozen? do
        try do
          callback.()
        after
          Agent.update(fixture, &%{&1 | frozen?: false})
        end
      else
        {:error, :unknown}
      end
    end

    @impl true
    def request(fixture, :get, path, nil) do
      Agent.get(fixture, fn fixture ->
        send(fixture.test, {:read, path})

        pulls = fixture.pulls

        case URI.parse(path) do
          %{path: ^pulls, query: query} when is_binary(query) ->
            assert URI.decode_query(query) == fixture.query
            {:ok, 200, fixture.prs}

          _ ->
            Map.fetch!(fixture.reads, path)
        end
      end)
    end

    def request(fixture, :post, path, body) do
      Agent.get_and_update(fixture, fn fixture ->
        assert path == fixture.pulls and fixture.frozen?
        send(fixture.test, {:post, body})
        pr = Map.put(fixture.pr, "body", body["body"])

        case fixture.reply do
          :issued -> {{:ok, 201, pr}, %{fixture | prs: [pr]}}
          :lost_after_creation -> {{:error, :timeout}, %{fixture | prs: [pr]}}
          :lost_before_creation -> {{:error, :timeout}, fixture}
        end
      end)
    end
  end

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    test = self()

    fixture =
      start_supervised!(
        {Agent,
         fn ->
           %{
             test: test,
             scope: {@repo, %{@target => @base, @branch => @head}},
             guard: :frozen,
             frozen?: false,
             on_guard: %{},
             reply: :issued,
             pulls: @pulls,
             query: %{"state" => "all", "head" => "example:#{@branch}", "base" => @target, "per_page" => "100"},
             pr: pr(),
             prs: [],
             reads: %{
               @base_path => branch(@target, @base),
               @head_path => branch(@branch, @head),
               @commit_path => commit(@tree)
             }
           }
         end}
      )

    opts = [repository: @repo, target: @target, candidate_namespace: @namespace, actor_id: @actor, transport: {FixtureTransport, fixture}, journal: Path.join(tmp_dir, "release.dets")]
    publisher = start_supervised!({ReleasePublisher, opts})
    coordinator = start_coordinator(publisher, @receipt)
    %{fixture: fixture, opts: opts, publisher: publisher, coordinator: coordinator}
  end

  test "opens one ordinary same-repository PR with exact provenance and reconciles repetitions", %{coordinator: coordinator, fixture: fixture} do
    assert publish(coordinator) == {:ok, @ref}

    assert_received {:post,
                     %{
                       "base" => @target,
                       "head" => @branch,
                       "title" => "Release " <> @head,
                       "body" => @body,
                       "maintainer_can_modify" => false
                     } = payload}

    assert map_size(payload) == 5

    assert publish(coordinator) == {:ok, @ref}
    update(fixture, prs: [Map.put(pr(), "state", "closed")])
    assert publish(coordinator) == {:ok, @ref}
    refute_received {:post, _}
  end

  test "reconciles a lost acknowledgment after both processes restart and evidence changes", %{coordinator: coordinator, fixture: fixture, opts: opts} do
    update(fixture, reply: :lost_after_creation)
    assert publish(coordinator) == {:error, :unknown}
    assert_received {:post, _}

    publisher = restart_publisher(opts)
    coordinator = start_coordinator(publisher, %{@receipt | attempt: "another-attempt", evidence: "another-receipt"})
    assert publish(coordinator) == {:ok, @ref}
    refute_received {:post, _}
  end

  test "a still invisible ambiguous attempt holds across a publisher restart", %{coordinator: coordinator, fixture: fixture, opts: opts} do
    update(fixture, reply: :lost_before_creation)
    assert publish(coordinator) == {:error, :unknown}
    assert_received {:post, _}

    publisher = restart_publisher(opts)
    assert publish(start_coordinator(publisher, @receipt)) == {:error, :unknown}
    refute_received {:post, _}
  end

  test "stale refs and loss of protection hold before publication", %{coordinator: coordinator, fixture: fixture} do
    for {path, ref, expected} <- [{@base_path, @target, @base}, {@head_path, @branch, @head}] do
      Agent.update(fixture, &put_in(&1.reads[path], branch(ref, @tree)))
      assert publish(coordinator) == {:error, :stale}
      Agent.update(fixture, &put_in(&1.reads[path], branch(ref, expected, false)))
      assert publish(coordinator) == {:error, :rejected}
      Agent.update(fixture, &put_in(&1.reads[path], branch(ref, expected)))
    end

    assert ReleaseCoordinator.publish(coordinator, @receipt.key, @candidate, @base) == {:error, :candidate_mismatch}
    refute_received {:post, _}
  end

  test "the write path holds on changes after observation and on unavailable exclusion", %{coordinator: coordinator, fixture: fixture} do
    for {path, changed, current} <- [
          {@base_path, branch(@target, @tree), branch(@target, @base)},
          {@head_path, branch(@branch, @base), branch(@branch, @head)},
          {@commit_path, commit(@base), commit(@tree)}
        ] do
      update(fixture, on_guard: %{path => changed})
      assert publish(coordinator) == {:error, :stale}
      Agent.update(fixture, &put_in(&1.reads[path], current))
    end

    update(fixture, guard: :unavailable)
    assert publish(coordinator) == {:error, :unknown}
    refute_received {:post, _}
  end

  test "rejects foreign scope or malformed intent before GitHub I/O", %{publisher: publisher} do
    for candidate <- [%{@candidate | repository: "example/other"}, %{@candidate | target: "other"}, %{@candidate | head: "main"}, %{}] do
      assert ReleasePublisher.current_snapshot(publisher, candidate) == {:error, :rejected}
    end

    for request <- [
          %{@request | snapshot: %{@snapshot | repository: "example/other"}},
          %{@request | snapshot: %{@snapshot | target: "other"}},
          %{@request | idempotency_key: "wrong-key"},
          %{@request | validation: %{@receipt | candidate: %{@candidate | head: @base}}},
          %{@request | validation: %{@receipt | evidence: ""}},
          %{}
        ] do
      assert ReleasePublisher.publish(publisher, request) == {:error, :rejected}
    end

    refute_received {:read, _}
    refute_received {:post, _}
  end

  test "unrecognized or conflicting PRs cannot cause another PR write", %{coordinator: coordinator, fixture: fixture} do
    pr = pr()

    for prs <- [
          [%{}],
          [pr, %{pr | "number" => 43}],
          [put_in(pr, ["user", "id"], @actor + 1)],
          [put_in(pr, ["head", "sha"], @base)],
          [put_in(pr, ["head", "repo", "full_name"], "example/fork")],
          [put_in(pr, ["base", "ref"], "other")],
          [%{pr | "body" => "different intent"}]
        ] do
      update(fixture, prs: prs)
      assert publish(coordinator) == {:error, :unknown}
    end

    refute_received {:post, _}
  end

  test "unverifiable REST observations hold and transport exits return unknown", %{coordinator: coordinator, fixture: fixture} do
    Agent.update(fixture, &put_in(&1.reads[@base_path], branch("unexpected", @base)))
    assert publish(coordinator) == {:error, :unknown}
    Agent.update(fixture, &put_in(&1.reads[@base_path], branch(@target, @base)))

    for observed <- [{:ok, 404, %{}}, {:ok, 200, %{}}, commit("bad-tree")] do
      Agent.update(fixture, &put_in(&1.reads[@commit_path], observed))
      assert publish(coordinator) == {:error, :unknown}
    end

    Agent.stop(fixture, :normal)
    assert publish(coordinator) == {:error, :unknown}
    refute_received {:post, _}
  end

  test "requires trusted options and keeps publisher context out of process status", %{opts: opts, publisher: publisher} do
    assert {:error, {:invalid_github_release_options, _}} =
             start_supervised(Supervisor.child_spec({ReleasePublisher, Keyword.delete(opts, :transport)}, id: :missing_transport))

    assert {:error, {:release_journal_unavailable, _}} =
             start_supervised(Supervisor.child_spec({ReleasePublisher, Keyword.put(opts, :journal, Path.join(opts[:journal], "bad"))}, id: :bad_path))

    assert {:status, ^publisher, _module, status} = :sys.get_status(publisher)
    refute inspect(status) =~ @repo
  end

  defp start_coordinator(publisher, receipt) do
    opts = [
      repository: @repo,
      target: @target,
      publisher: {ReleasePublisher, publisher},
      read_validation: fn @validation_key -> {:passed, receipt} end
    ]

    start_supervised!({ReleaseCoordinator, opts})
  end

  defp restart_publisher(opts) do
    stop_supervised!(ReleaseCoordinator)
    stop_supervised!(ReleasePublisher)
    start_supervised!({ReleasePublisher, opts})
  end

  defp pr do
    %{
      "number" => 42,
      "state" => "open",
      "body" => @body,
      "user" => %{"id" => @actor},
      "base" => %{"sha" => @base, "ref" => @target, "repo" => %{"full_name" => @repo}},
      "head" => %{"sha" => @head, "ref" => @branch, "repo" => %{"full_name" => @repo}}
    }
  end

  defp publish(coordinator), do: ReleaseCoordinator.publish(coordinator, @validation_key, @candidate, @tree)
  defp update(fixture, entries), do: Agent.update(fixture, &Map.merge(&1, Map.new(entries)))
  defp branch(ref, sha, protected \\ true), do: {:ok, 200, %{"name" => ref, "protected" => protected, "commit" => %{"sha" => sha}}}
  defp commit(tree), do: {:ok, 200, %{"sha" => @head, "tree" => %{"sha" => tree}}}
end
