defmodule SymphonyElixir.GitHub.OperatorPublicationTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.OperatorPublication

  @repo "example/project"
  @target "release/integration"
  @namespace "symphony/candidate"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @actor 42
  @snapshot %{repository: @repo, target: @target, base: @base, head: @head, tree: @tree}
  @branch "#{@namespace}/#{@head}"
  @ref "refs/heads/#{@branch}"
  @root "/repos/#{@repo}"
  @head_path @root <> "/branches/" <> URI.encode(@branch, &URI.char_unreserved?/1)
  @target_path @root <> "/branches/" <> URI.encode(@target, &URI.char_unreserved?/1)
  @commit_path @root <> "/git/commits/#{@head}"
  @pulls @root <> "/pulls"

  setup do
    {:ok, data} = Agent.start_link(fn -> %{ref: :missing, pr: [], post: 0, create: 0, base: @base} end)
    path = Path.join(System.tmp_dir!(), "operator-publication-#{System.unique_integer([:positive])}.dets")
    on_exit(fn -> File.rm(path) end)

    opts = [
      repository: @repo,
      target: @target,
      candidate_namespace: @namespace,
      actor_id: @actor,
      gh_path: "/test/bin/gh",
      journal: path,
      runner: fn _, args, _ -> github(data, args) end,
      candidate_ref: git(data)
    ]

    %{data: data, opts: opts}
  end

  test "verifies the immutable ref before creating one draft and reconciles after restart", %{data: data, opts: opts} do
    {:ok, first} = OperatorPublication.start_link(opts)

    assert {:ok, %{candidate_ref: @ref, pull_request: %{status: :awaiting_admission, draft: true, number: 7}}} =
             OperatorPublication.publish(first, @snapshot)

    GenServer.stop(first)
    {:ok, recovered} = OperatorPublication.start_link(opts)

    assert {:ok, %{candidate_ref: @ref, pull_request: %{status: :awaiting_admission, number: 7}}} =
             OperatorPublication.publish(recovered, @snapshot)

    assert %{create: 1, post: 1} = Agent.get(data, & &1)
    GenServer.stop(recovered)
  end

  test "an unresolved POST is held rather than retried", %{data: data, opts: opts} do
    Agent.update(data, &Map.put(&1, :lose_post, true))
    {:ok, first} = OperatorPublication.start_link(opts)
    assert {:error, :unknown} = OperatorPublication.publish(first, @snapshot)
    GenServer.stop(first)

    {:ok, recovered} = OperatorPublication.start_link(opts)
    assert {:error, :unknown} = OperatorPublication.publish(recovered, @snapshot)
    assert %{create: 1, post: 1} = Agent.get(data, & &1)
    GenServer.stop(recovered)
  end

  test "out-of-scope, mutable refs, and stale candidates cannot open a draft", %{data: data, opts: opts} do
    {:ok, server} = OperatorPublication.start_link(opts)
    assert {:error, :out_of_scope} = OperatorPublication.publish(server, %{@snapshot | target: "main"})
    Agent.update(data, &%{&1 | ref: {:ok, %{head: @head, immutable: false}}})
    assert {:error, :ref_not_immutable} = OperatorPublication.publish(server, @snapshot)
    Agent.update(data, &%{&1 | base: String.duplicate("d", 40)})
    assert {:error, :stale_base} = OperatorPublication.publish(server, @snapshot)
    assert %{create: 0, post: 0} = Agent.get(data, & &1)
    GenServer.stop(server)
  end

  test "reports an absent owner and refuses an invalid journal", %{opts: opts} do
    assert {:error, :unknown} = OperatorPublication.publish(:missing_publication_owner, @snapshot)

    assert {:error, :invalid_pending_batch_pr_options} =
             GenServer.start(OperatorPublication, Keyword.put(opts, :journal, "relative.dets"))
  end

  test "malformed snapshot cannot start a CLI or write", %{data: data, opts: opts} do
    {:ok, server} = OperatorPublication.start_link(opts)
    assert {:error, :invalid_operator_draft_cli_options} = OperatorPublication.publish(server, %{@snapshot | head: "bad"})
    assert %{create: 0, post: 0} = Agent.get(data, & &1)
    GenServer.stop(server)
  end

  test "the draft journal transport rejects all reads and writes outside an active scope", %{opts: opts} do
    {:ok, server} = OperatorPublication.start_link(opts)
    # Inspect the composed adapter, then invoke the same callback the draft
    # journal uses to verify an idle or expired scope is closed.
    %{journal: journal} = :sys.get_state(server)
    %{request: request} = :sys.get_state(journal)
    assert {:error, :out_of_scope} = request.(:get, @pulls, nil)
    assert {:error, :out_of_scope} = request.(:post, @pulls, %{})
    GenServer.stop(server)
  end

  defp git(data) do
    %{
      base: fn @repo, @target -> Agent.get(data, &{:ok, &1.base}) end,
      commit: fn @repo, @head -> {:ok, %{head: @head, tree: @tree}} end,
      read_ref: fn @repo, @ref -> Agent.get(data, & &1.ref) end,
      claim: fn %{ref: @ref} -> :claimed end,
      create_ref: fn %{ref: @ref, head: @head} ->
        Agent.update(data, &%{&1 | ref: {:ok, %{head: @head, immutable: true}}, create: &1.create + 1})
        :unknown
      end
    }
  end

  defp github(data, args) do
    case Enum.slice(args, 10, 6) do
      ["GET", _, _, _, _, "/user"] ->
        json(%{"id" => @actor})

      ["GET", _, _, _, _, @head_path] ->
        json(%{"name" => @branch, "commit" => %{"sha" => @head}})

      ["GET", _, _, _, _, @target_path] ->
        json(%{"name" => @target, "commit" => %{"sha" => @base}})

      ["GET", _, _, _, _, @commit_path] ->
        json(%{"sha" => @head, "tree" => %{"sha" => @tree}, "parents" => [%{"sha" => @base}]})

      ["GET", _, _, _, _, @pulls <> "?" <> _] ->
        Agent.get(data, &json(&1.pr))

      ["POST", _, _, _, _, @pulls] ->
        draft(data, args)
    end
  end

  defp draft(data, args) do
    marker =
      Enum.find_value(args, fn
        "body=" <> marker -> marker
        _ -> nil
      end)

    pr = %{
      "number" => 7,
      "state" => "open",
      "draft" => true,
      "body" => marker,
      "user" => %{"id" => @actor},
      "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
      "head" => %{"ref" => @branch, "sha" => @head, "repo" => %{"full_name" => @repo}}
    }

    Agent.update(data, fn %{ref: {:ok, %{head: @head, immutable: true}}} = state ->
      %{state | post: state.post + 1, pr: if(state[:lose_post], do: [], else: [pr])}
    end)

    {:error, :timeout}
  end

  defp json(value), do: {:ok, Jason.encode!(value)}
end
