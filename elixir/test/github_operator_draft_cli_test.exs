defmodule SymphonyElixir.GitHub.OperatorDraftCliTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.{OperatorDraftCli, ReleasePublisher}

  @repo "example/project"
  @target "release/v1.2"
  @namespace "batch/candidates"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @actor 42
  @branch "#{@namespace}/#{@head}"
  @prefix "/repos/#{@repo}/"
  @pulls @prefix <> "pulls"
  @target_path @prefix <> "branches/release%2Fv1.2"
  @head_path @prefix <> "branches/batch%2Fcandidates%2F#{@head}"
  @commit_path @prefix <> "git/commits/#{@head}"
  @compare_path @prefix <> "compare/#{@base}...#{@head}?per_page=1"
  @scope [repository: @repo, target: @target, candidate_namespace: @namespace, actor_id: @actor]
  @opts @scope ++ [base: @base, head: @head, tree: @tree, gh_path: "/test/bin/gh"]
  @key :crypto.hash(:sha256, :erlang.term_to_binary({:pending_batch_pr, @repo, @target, @branch, @base, @head, @tree}))
       |> Base.encode16(case: :lower)
  @body %{
    "base" => @target,
    "head" => @branch,
    "title" => "Symphony batch #{String.slice(@head, 0, 12)}",
    "body" => "<!-- symphony-pending-batch:#{@key} -->\n\nPending admission for the exact combined candidate.",
    "draft" => true,
    "maintainer_can_modify" => false
  }

  test "read-only mode allows only exact reads, with no ambient environment or shell" do
    request = client([], fn _ -> {:ok, "[]"} end)
    list = @pulls <> "?" <> ReleasePublisher.pulls_query(@repo, @branch, @target)

    for path <- [list, @target_path, @head_path, @commit_path, @compare_path] do
      assert {:ok, []} = request.(:get, path, nil)
      assert_receive {:call, "/usr/bin/env", args, 5_000}

      assert Enum.take(args, 9) == [
               "-i",
               "HOME=#{System.user_home()}",
               "PATH=/usr/bin:/bin",
               "GH_PROMPT_DISABLED=1",
               "GH_NO_UPDATE_NOTIFIER=1",
               "/test/bin/gh",
               "api",
               "--hostname",
               "github.com"
             ]

      assert Enum.slice(args, 9, 2) == ["--method", "GET"]
      assert List.last(args) == path
    end

    assert {:error, :out_of_scope} = request.(:get, "/user", nil)
    assert {:error, :out_of_scope} = request.(:get, @pulls, nil)
    assert {:error, :out_of_scope} = request.(:get, list <> "&page=2", nil)
    assert {:error, :out_of_scope} = request.(:get, @target_path, %{})
    assert {:error, :out_of_scope} = request.(:get, @compare_path, %{})
    assert {:error, :out_of_scope} = request.(:get, @compare_path <> "&page=2", nil)
    assert {:error, :out_of_scope} = request.(:get, @prefix <> "compare/#{@head}...#{@base}?per_page=1", nil)
    assert {:error, :out_of_scope} = request.(:get, String.replace(@compare_path, @repo, "other/project"), nil)
    assert {:error, :out_of_scope} = request.(:post, @compare_path, @body)
    assert {:error, :out_of_scope} = request.(:post, @pulls, @body)
    assert {:error, :out_of_scope} = request.(:put, @pulls <> "/1/merge", %{})
    refute_received {:call, _, _, _}
  end

  test "wrong body, ref or action are blocked and an exact draft is attempted only once" do
    runner = fn args ->
      if List.last(args) == "/user", do: {:ok, ~s({"id":42})}, else: {:error, :timeout}
    end

    request = client([allow_create: true, timeout_ms: 15], runner)
    assert {:error, :out_of_scope} = request.(:post, @pulls, %{@body | "draft" => false})
    assert {:error, :out_of_scope} = request.(:post, @pulls, %{@body | "head" => "unexpected"})
    assert {:error, :out_of_scope} = request.(:post, @pulls, %{@body | "body" => "replaced"})
    assert {:error, :out_of_scope} = request.(:post, @pulls <> "/1", @body)
    refute_received {:call, _, _, _}

    assert {:error, :timeout} = request.(:post, @pulls, @body)
    assert_receive {:call, "/usr/bin/env", auth, 15}
    assert List.last(auth) == "/user"
    assert_receive {:call, "/usr/bin/env", args, 15}
    assert Enum.slice(args, 9, 2) == ["--method", "POST"]

    assert Enum.drop(args, 15) == [
             @pulls,
             "--raw-field",
             "base=#{@target}",
             "--raw-field",
             "head=#{@branch}",
             "--raw-field",
             "title=#{@body["title"]}",
             "--raw-field",
             "body=#{@body["body"]}",
             "--field",
             "draft=true",
             "--field",
             "maintainer_can_modify=false"
           ]

    assert {:error, :already_attempted} = request.(:post, @pulls, @body)
    refute_received {:call, _, _, _}
  end

  test "wrong actor, authentication failure, and timed out identity lookup produce no POST" do
    for {reply, expected} <- [
          {{:ok, ~s({"id":24})}, :identity_unverified},
          {{:error, :unavailable}, :identity_unverified},
          {{:error, :timeout}, :timeout}
        ] do
      request = client([allow_create: true], fn _ -> reply end)
      assert {:error, ^expected} = request.(:post, @pulls, @body)
      assert_receive {:call, _, args, _}
      assert List.last(args) == "/user"
      assert {:error, :already_attempted} = request.(:post, @pulls, @body)
      refute_received {:call, _, _, _}
    end
  end

  test "malformed, oversized and thrown results are unknown without revealing details" do
    for value <- [{:ok, "bad JSON"}, {:ok, "42"}, {:ok, String.duplicate("x", 1_048_577)}] do
      req = client([], fn _ -> value end)
      assert {:error, :unknown} = req.(:get, @target_path, nil)
    end

    request = client([], fn _ -> raise "sensitive details" end)
    assert {:error, :unknown} = request.(:get, @target_path, nil)
  end

  test "rejects apparently out of scope settings" do
    for override <- [
          [target: @namespace <> "/other"],
          [base: @head],
          [head: "bad"],
          [actor_id: 0],
          [gh_path: "relative"],
          [repository: "../wrong"],
          [allow_create: "true"],
          [timeout_ms: 30_001]
        ] do
      assert {:stop, :invalid_operator_draft_cli_options} = OperatorDraftCli.init(Keyword.merge(@opts, override))
    end

    assert {:stop, :invalid_operator_draft_cli_options} = OperatorDraftCli.init(Keyword.delete(@opts, :target))
    assert {:stop, :invalid_operator_draft_cli_options} = OperatorDraftCli.init(Keyword.delete(@opts, :tree))
    {:ok, pid} = OperatorDraftCli.start_link(@opts)
    call = OperatorDraftCli.transport(pid)
    GenServer.stop(pid)
    assert {:error, :unknown} = call.(:get, @target_path, nil)
  end

  @tag :tmp_dir
  test "default executable runner bounds process time and output", %{tmp_dir: dir} do
    exe = Path.join(dir, "fake-gh")

    fixture = fn script ->
      File.write!(exe, script)
      File.chmod!(exe, 0o700)
    end

    call = fn timeout -> client([gh_path: exe, timeout_ms: timeout], nil) end
    fixture.("#!/bin/sh\nprintf '{}'")
    assert {:ok, %{}} = call.(1000).(:get, @target_path, nil)
    fixture.("#!/bin/sh\nexit 3")
    assert {:error, :unknown} = call.(1000).(:get, @target_path, nil)
    fixture.("#!/bin/sh\nexec /bin/sleep 0.2")
    assert {:error, :timeout} = call.(25).(:get, @target_path, nil)
    fixture.("#!/bin/sh\nexec /usr/bin/yes x")
    assert {:error, :unknown} = call.(1000).(:get, @target_path, nil)
  end

  defp client(opts, responder) do
    observer = self()

    runner =
      if responder do
        fn exe, args, ms ->
          send(observer, {:call, exe, args, ms})
          responder.(args)
        end
      end

    config = Keyword.merge(@opts, Keyword.put(opts, :runner, runner))
    pid = start_supervised!({OperatorDraftCli, config}, id: make_ref())
    OperatorDraftCli.transport(pid)
  end
end
