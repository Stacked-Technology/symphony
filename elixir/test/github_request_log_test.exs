defmodule SymphonyElixir.GitHub.RequestLogTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.GitHub.{AgentTool, OperatorCli, RequestLog}

  @switch "SYMPHONY_LOG_GITHUB_REQUESTS"
  @repo "synthetic/private-repo"
  @path "/repos/#{@repo}/pulls/713"

  setup do
    previous = System.get_env(@switch)

    on_exit(fn ->
      RequestLog.close()
      if previous, do: System.put_env(@switch, previous), else: System.delete_env(@switch)
    end)
  end

  @tag :tmp_dir
  test "operator records attempted calls only when enabled", %{tmp_dir: dir} do
    owner = self()
    File.chmod!(dir, 0o700)

    runner = fn _, args, _ ->
      send(owner, {:attempt, List.last(args)})
      {:ok, ~s({"body":"synthetic-response"})}
    end

    opts = [repository: @repo, target: "integration", number: 713, head: String.duplicate("a", 40)]
    cli = start_supervised!({OperatorCli, opts ++ [gh_path: "/fake/gh", runner: runner]})

    request = OperatorCli.transport(cli)
    System.delete_env(@switch)
    assert :ok = RequestLog.configure(dir)
    assert {:ok, _} = request.(:get, @path, nil)
    assert_received {:attempt, @path}
    assert File.ls!(dir) == []

    System.put_env(@switch, "1")
    assert :ok = RequestLog.configure(dir)

    assert {:error, :out_of_scope} = request.(:get, @path <> "/comments", nil)
    assert {:ok, _} = request.(:get, @path, nil)

    assert ["github_call client=operator_cli bucket_hint=core method=GET operation=pull"] = records(dir)
    assert_received {:attempt, @path}
    refute_received {:attempt, _}

    assert :ok = RequestLog.configure(dir)
    assert ["github_call client=operator_cli bucket_hint=core method=GET operation=pull"] = records(dir)
  end

  @tag :tmp_dir
  test "agent HTTP attempts use fixed labels without recording request or response data", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    System.put_env(@switch, "1")
    assert :ok = RequestLog.configure(dir)
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    owner = self()

    Req.default_options(
      plug: fn conn ->
        send(owner, :attempt)
        conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.send_resp(200, ~s({"body":"synthetic-response"}))
      end
    )

    tracker_settings = %{provider: %{"repo" => @repo, "token" => "synthetic-token"}}

    args = %{"method" => "GET", "path" => @path <> "?param=synthetic-query"}
    assert %{"success" => true} = AgentTool.execute("github_api", args, tracker_settings: tracker_settings)

    assert ["github_call client=tool_http bucket_hint=core method=GET operation=pull"] = records(dir)
    assert_received :attempt
    refute_received :attempt
  end

  @tag :tmp_dir
  test "an unsafe log directory does not fall back to application logging", %{tmp_dir: dir} do
    File.chmod!(dir, 0o755)
    System.put_env(@switch, "1")

    log =
      capture_log(fn ->
        assert :ok = RequestLog.configure(dir)
        assert :ok = RequestLog.rest(:operator_cli, "GET", @path)
      end)

    refute log =~ "github_call client="
    assert File.ls!(dir) == []
  end

  @tag :tmp_dir
  test "logging rejects a linked wrap file", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    unrelated = Path.join(dir, "unrelated")
    File.write!(unrelated, "untouched")
    File.ln_s!(unrelated, Path.join(dir, "github_calls.log.1"))
    System.put_env(@switch, "1")

    assert capture_log(fn ->
             assert :ok = RequestLog.configure(dir)
             assert :ok = RequestLog.rest(:operator_cli, "GET", @path)
           end) =~ "could not open its private rotating log"

    assert File.read!(unrelated) == "untouched"
    assert {:error, :no_such_log} = :disk_log.sync(:symphony_github_calls)
  end

  @tag :tmp_dir
  test "operation labels are finite across supported routes and buckets", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    assert :ok = RequestLog.ready_graphql(:mark_ready)
    System.put_env(@switch, "1")
    assert :ok = RequestLog.configure(dir)
    assert :ok = RequestLog.ready_graphql(:draft_identity)
    assert :ok = RequestLog.ready_graphql(:mark_ready)

    routes = [
      {"/graphql", "graphql", "other"},
      {"/search/code", "code_search", "search"},
      {"/search/issues", "search", "search"},
      {"/user", "core", "user"},
      {"/repos/x/y/issues", "core", "issue_list"},
      {"/repos/x/y/issues/2", "core", "issue"},
      {"/repos/x/y/issues/2/comments", "core", "issue_comments"},
      {"/repos/x/y/pulls", "core", "pull_list"},
      {"/repos/x/y/pulls/2/merge", "core", "pull_merge"},
      {"/repos/x/y/actions/runs", "core", "actions_runs"},
      {"/repos/x/y/branches/a", "core", "branch"},
      {"/repos/x/y/branches/a/protection", "core", "branch_protection"},
      {"/repos/x/y/git/commits/a", "core", "git_commit"},
      {"/repos/x/y/compare/a...b", "core", "compare"},
      {"/unclassified", "other", "other"}
    ]

    expected =
      for {path, bucket, operation} <- routes do
        assert :ok = RequestLog.rest(:tool_http, "GET", path)
        "github_call client=tool_http bucket_hint=#{bucket} method=GET operation=#{operation}"
      end

    assert records(dir) == [
             "github_call client=operator_ready_cli bucket_hint=graphql method=POST operation=draft_identity",
             "github_call client=operator_ready_cli bucket_hint=graphql method=POST operation=mark_ready"
             | expected
           ]
  end

  defp records(dir) do
    assert :ok = :disk_log.sync(:symphony_github_calls)
    log = File.read!(Path.join(dir, "github_calls.log.1"))
    Regex.scan(~r/github_call[^\n]*/, log) |> List.flatten()
  end
end
