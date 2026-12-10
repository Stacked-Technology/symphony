defmodule SymphonyElixir.OperatorProgressAdaptersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.OperatorProgressAdapters

  @repo "example/project"
  @target "delivery/integration"
  @namespace "ops/draft"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @candidate %{repository: @repo, target: @target, base: @base, head: @head, tree: @tree, number: 7}
  @settings %{repository: @repo, target: @target, candidate_namespace: @namespace, actor_id: 42, gh_path: "/test/bin/gh"}
  @plan %{operations: ~w(progress_policy progress_claim progress_request_admission progress_admission progress_review)}
  @api "/repos/#{@repo}"
  @rest_pr "#{@api}/pulls/7"
  @rest_commit "#{@api}/git/commits/#{@head}"
  @rest_target "#{@api}/branches/delivery%2Fintegration"
  @true_branch "#{@namespace}/#{@head}"
  @node "PR_scope_7"

  test "translates only scoped, exact command evidence" do
    callbacks =
      build(fn
        "progress_policy", %{"action" => action, "candidate" => exact, "proof" => proof} ->
          assert proof["current_base"] == @base
          reply(exact, "allow", %{"action" => action})

        "progress_claim", %{"action" => "mark_ready" = action, "candidate" => exact} ->
          reply(exact, "dispatch", %{"action" => action})

        "progress_claim", %{"action" => "request_admission" = action, "candidate" => exact} ->
          reply(exact, "claimed", %{"action" => action})

        "progress_request_admission", %{"candidate" => exact} ->
          reply(exact, "accepted")

        "progress_admission", %{"candidate" => exact} ->
          reply(exact, "passed", %{"evidence" => "ci-run-123"})

        "progress_review", %{"candidate" => exact} ->
          reply(exact, "approved", %{"evidence" => "review-456"})
      end)

    assert :allow == callbacks.policy.(:mark_ready, @candidate, observation(:draft))
    assert :allow == callbacks.policy.(:request_admission, @candidate, observation(:ready))
    assert :dispatch == callbacks.claim.(:mark_ready, @candidate)
    assert :claimed == callbacks.claim.(:request_admission, @candidate)
    assert :accepted == callbacks.request_admission.(@candidate)
    admission = %{candidate: @candidate, outcome: :passed, evidence: "ci-run-123"}
    assert {:ok, ^admission} = callbacks.admission.(@candidate)
    assert {:ok, %{candidate: @candidate, outcome: :approved, evidence: "review-456"} = review} = callbacks.review.(@candidate)
    proof = %{observation: observation(:ready), admission: admission, review: review}
    assert :allow == callbacks.policy.(:merge, @candidate, proof)
  end

  test "unknown or mismatched data never authorizes anything" do
    for response <- [
          fn _ -> {:hold, :unknown} end,
          fn data -> reply(%{data["candidate"] | "number" => 8}, "dispatch") end,
          fn data -> reply(data["candidate"], "dispatch", %{"action" => "unrecognized"}) end,
          fn data -> reply(data["candidate"], "passed", %{"evidence" => " "}) end,
          fn _ -> throw(:unavailable) end
        ] do
      a = build(fn _, data -> response.(data) end)
      assert :unknown == a.claim.(:mark_ready, @candidate)
      assert :unknown == a.request_admission.(@candidate)
      assert :unknown == a.admission.(@candidate)
      assert :unknown == a.review.(@candidate)
      assert :hold == a.policy.(:mark_ready, @candidate, observation(:draft))
    end

    no_command = build(fn _, _ -> flunk("must not invoke unscoped command") end)
    assert :unknown == no_command.admission.(%{@candidate | target: "main"})
    assert :unknown == no_command.claim.(:merge, @candidate)
    assert :hold == no_command.policy.(:push, @candidate, observation(:draft))
    assert :hold == no_command.policy.(:mark_ready, @candidate, %{})
    assert :hold == no_command.policy.(:mark_ready, @candidate, observation(:ready))
    assert :hold == no_command.policy.(:merge, @candidate, %{observation: observation(:ready)})
    assert {:error, :unknown} == no_command.mark_ready.(%{@candidate | tree: "not SHA"})
  end

  test "pending and unrequested are explicit, not inferred from a bad response" do
    for status <- ["pending", "not_requested"] do
      a = build(fn _, %{"candidate" => exact} -> reply(exact, status) end)
      assert a.admission.(@candidate) == Map.fetch!(%{"pending" => :pending, "not_requested" => :not_requested}, status)
      assert a.review.(@candidate) == if(status == "pending", do: :pending, else: :unknown)
    end
  end

  test "only a bounded, exact unattributed terminal admission failure is actionable" do
    fixed = %{"kind" => "unattributed", "run_id" => 1234, "attempt" => 2}
    a = build(fn "progress_admission", %{"candidate" => exact} -> reply(exact, "failed", fixed) end)

    assert {:ok, %{candidate: @candidate, outcome: :unattributed_failure, run_id: 1234, attempt: 2}} =
             a.admission.(@candidate)

    for invalid <- [
          %{},
          %{fixed | "run_id" => "raw CLI output"},
          %{fixed | "attempt" => 0},
          %{fixed | "kind" => "cancelled"},
          Map.put(fixed, "error", "untrusted log text")
        ] do
      a = build(fn "progress_admission", %{"candidate" => exact} -> reply(exact, "failed", invalid) end)
      assert :unknown = a.admission.(@candidate)
    end
  end

  test "config scopes cannot be omitted or malformed" do
    bad = {:error, :invalid_progress_adapter_settings}
    assert bad == OperatorProgressAdapters.build(nil, @plan)
    assert bad == OperatorProgressAdapters.build(@settings, %{})
    assert bad == OperatorProgressAdapters.build(@settings, %{operations: []})
    assert bad == OperatorProgressAdapters.build(%{@settings | target: @namespace}, @plan)
    assert bad == OperatorProgressAdapters.build(%{@settings | gh_path: "relative"}, @plan)
  end

  test "actual read/mark-ready callbacks wire the exact REST and GraphQL clients" do
    {:ok, draft} = Agent.start_link(fn -> true end)
    test = self()

    runner = fn _, args, _ ->
      case Enum.drop(args, 9) do
        ["--method", "GET", "/user"] ->
          json(%{"id" => 42})

        ["--method", "POST", "graphql", "--raw-field", "query=query SymphonyDraftIdentity" <> _ | _] ->
          json(graph_document())

        ["--method", "POST", "graphql", "--raw-field", "query=mutation SymphonyMarkExactDraftReady" <> _ | fields] ->
          send(test, {:mutation, fields})
          Agent.update(draft, fn _ -> false end)
          {:error, :timeout}

        ["--method", "GET" | fields] ->
          rest(List.last(fields), Agent.get(draft, & &1))
      end
    end

    {:ok, a} = OperatorProgressAdapters.build(Map.put(@settings, :runner, runner), @plan)
    assert {:ok, %{state: :draft}} = a.read.(@candidate)
    assert {:ok, :ready} = a.mark_ready.(@candidate)
    assert_received {:mutation, ["--raw-field", "id=" <> @node]}
    assert {:ok, :ready} = a.mark_ready.(@candidate)
    refute_received {:mutation, _}
  end

  test "an unavailable CLI cannot crash the coordinator or advance readiness" do
    broken = Map.put(@settings, :runner, nil)
    {:ok, a} = OperatorProgressAdapters.build(broken, @plan)
    assert {:error, :unknown} == a.mark_ready.(@candidate)

    dead =
      Map.put(@settings, :runner, fn _, args, _ ->
        if "graphql" in args, do: Process.exit(self(), :kill), else: rest(List.last(args), true)
      end)

    {:ok, a} = OperatorProgressAdapters.build(dead, @plan)
    assert {:error, :unknown} == a.mark_ready.(@candidate)
  end

  defp build(command) do
    {:ok, callbacks} = OperatorProgressAdapters.build(@settings, @plan, fn @plan, op, json -> command.(op, json) end)
    callbacks
  end

  defp observation(phase), do: %{candidate: @candidate, current_base: @base, state: phase}
  defp reply(candidate, status, extra \\ %{}), do: {:ok, Map.merge(%{"candidate" => candidate, "status" => status}, extra)}

  defp rest(@rest_pr, draft) do
    json(%{
      "number" => 7,
      "state" => "open",
      "merged" => false,
      "draft" => draft,
      "user" => %{"id" => 42},
      "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
      "head" => %{"ref" => @true_branch, "sha" => @head, "repo" => %{"full_name" => @repo}}
    })
  end

  defp rest(@rest_commit, _), do: json(%{"sha" => @head, "tree" => %{"sha" => @tree}})
  defp rest(@rest_target, _), do: json(%{"name" => @target, "commit" => %{"sha" => @base}})

  defp graph_document do
    %{
      "data" => %{
        "repository" => %{
          "nameWithOwner" => @repo,
          "pullRequest" => %{
            "id" => @node,
            "number" => 7,
            "state" => "OPEN",
            "isDraft" => true,
            "baseRefName" => @target,
            "headRefName" => @true_branch,
            "baseRefOid" => @base,
            "headRefOid" => @head,
            "headRepository" => %{"nameWithOwner" => @repo},
            "author" => %{"databaseId" => 42}
          }
        }
      }
    }
  end

  defp json(data), do: {:ok, Jason.encode!(data)}
end
