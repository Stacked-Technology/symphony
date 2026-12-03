defmodule SymphonyElixir.GitHub.OperatorBatchReadTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.OperatorBatchRead

  @repo "example/project"
  @target "release/integration"
  @namespace "ops/batch"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @merge String.duplicate("d", 40)
  @other String.duplicate("e", 40)
  @actor 42
  @candidate %{repository: @repo, target: @target, number: 7, base: @base, head: @head, tree: @tree}
  @config %{
    repository: @repo,
    target: @target,
    candidate_namespace: @namespace,
    actor_id: @actor,
    gh_path: "/test/bin/gh",
    mode: :merge
  }
  @api "/repos/#{@repo}"
  @pr "#{@api}/pulls/7"
  @head_path "#{@api}/git/commits/#{@head}"
  @merge_path "#{@api}/git/commits/#{@merge}"
  @base_path "#{@api}/branches/release%2Fintegration"
  @pr_doc %{
    "number" => 7,
    "state" => "open",
    "merged" => false,
    "draft" => true,
    "base" => %{"ref" => @target, "sha" => @base, "repo" => %{"full_name" => @repo}},
    "head" => %{"sha" => @head, "ref" => "#{@namespace}/#{@head}", "repo" => %{"full_name" => @repo}},
    "user" => %{"id" => @actor},
    "mergeable" => true,
    "html_url" => "https://invalid.example"
  }
  @docs %{
    @pr => @pr_doc,
    @head_path => %{"sha" => @head, "tree" => %{"sha" => @tree}},
    @base_path => %{"name" => @target, "commit" => %{"sha" => @base}},
    @merge_path => %{"sha" => @merge, "tree" => %{"sha" => @tree}, "parents" => [%{"sha" => @base}, %{"sha" => @head}]}
  }

  test "exact draft and ready observations, canonical links, and fresh target" do
    assert {:ok, %{candidate: @candidate, state: :draft, current_base: @base, links: links} = record} =
             read(@docs)

    assert links.pull_request == "https://github.com/#{@repo}/pull/7"
    assert links.candidate_commit == "https://github.com/#{@repo}/commit/#{@head}"
    refute Map.has_key?(record, :review)
    refute Map.has_key?(record, :admission)
    readied = put_in(@docs[@pr]["draft"], false)
    next = put_in(readied[@base_path]["commit"]["sha"], @other)
    assert {:ok, %{state: :ready, current_base: @other}} = read(next)
    assert :unknown = read(put_in(readied[@pr]["base"]["sha"], @other))
  end

  test "verified merged commit requires exact tree and ordered parents" do
    docs = Map.update!(@docs, @pr, &Map.merge(&1, %{"state" => "closed", "merged" => true, "draft" => false, "merge_commit_sha" => @merge}))
    assert {:ok, %{state: :merged, merge_commit: @merge, links: %{merge_commit: link}}} = read(docs)
    assert link == "https://github.com/#{@repo}/commit/#{@merge}"
    assert :unknown = read(put_in(docs[@merge_path]["parents"], [%{"sha" => @head}, %{"sha" => @base}]))
    assert :unknown = read(put_in(docs[@merge_path]["parents"], [nil]))
    assert :unknown = read(put_in(docs[@merge_path]["tree"]["sha"], @other))
    assert :unknown = read(put_in(docs[@pr]["merge_commit_sha"], nil))
    assert :unknown = read(put_in(docs[@pr]["merged"], false))
    squash = put_in(docs[@merge_path]["parents"], [%{"sha" => @base}])
    assert {:ok, %{state: :merged}} = OperatorBatchRead.read(%{@config | mode: :squash}, @candidate, request(squash))
  end

  test "forged scope, missing or conflicting evidence, and remote failure are unknown" do
    for docs <- [
          put_in(@docs[@pr]["user"]["id"], 123),
          put_in(@docs[@pr]["number"], 8),
          put_in(@docs[@pr]["base"]["repo"]["full_name"], "other/project"),
          put_in(@docs[@pr]["base"]["sha"], "bad"),
          put_in(@docs[@pr]["head"]["ref"], @target),
          put_in(@docs[@pr]["head"]["sha"], @other),
          put_in(@docs[@head_path]["tree"]["sha"], @other),
          put_in(@docs[@base_path]["name"], "other"),
          Map.delete(@docs, @head_path)
        ] do
      assert :unknown = read(docs)
    end

    assert :unknown = OperatorBatchRead.read(@config, %{@candidate | target: "main"}, fn _, _, _ -> flunk() end)
    assert :unknown = OperatorBatchRead.read(@config, @candidate, fn _, _, _ -> throw(:unavailable) end)
    assert :unknown = OperatorBatchRead.read(@config, @candidate, nil)
    assert :unknown = OperatorBatchRead.read(%{@config | candidate_namespace: @target}, @candidate)
  end

  test "operator CLI only issues the scoped GET reads" do
    owner = self()

    run = fn "/usr/bin/env", args, _ ->
      send(owner, {:cli, Enum.at(args, 10), List.last(args)})
      {:ok, Jason.encode!(Map.fetch!(@docs, List.last(args)))}
    end

    assert {:ok, %{state: :draft}} = OperatorBatchRead.read(Map.put(@config, :runner, run), @candidate)
    assert_received {:cli, "GET", @pr}
    assert_received {:cli, "GET", @head_path}
    assert_received {:cli, "GET", @base_path}
    refute_received {:cli, _, _}

    assert :unknown = OperatorBatchRead.read(Map.put(@config, :runner, fn _, _, _ -> {:error, :timeout} end), @candidate)
  end

  @tag capture_log: true
  test "failed CLI startup and a dead CLI are read failures" do
    assert :unknown = OperatorBatchRead.read(%{@config | gh_path: "relative"}, @candidate)
    crashing = Map.put(@config, :runner, fn _, _, _ -> Process.exit(self(), :kill) end)
    assert :unknown = OperatorBatchRead.read(crashing, @candidate)
  end

  defp read(docs), do: OperatorBatchRead.read(@config, @candidate, request(docs))

  defp request(docs), do: fn :get, path, nil -> Map.fetch(docs, path) end
end
