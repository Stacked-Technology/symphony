defmodule SymphonyElixir.GitHub.OperatorCliTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.OperatorCli

  @repo "example/project"
  @target "release/v1.2"
  @head String.duplicate("a", 40)
  @base String.duplicate("c", 40)
  @compare "/repos/#{@repo}/compare/#{@base}...#{@head}?per_page=1"
  @result String.duplicate("b", 40)
  @pr "/repos/#{@repo}/pulls/17"
  @merge @pr <> "/merge"
  @branch "/repos/#{@repo}/branches/release%2Fv1.2"
  @protection @branch <> "/protection"
  @candidate "/repos/#{@repo}/git/commits/#{@head}"
  @merged "/repos/#{@repo}/git/commits/#{@result}"
  @merge_body %{"sha" => @head, "merge_method" => "squash"}
  @closed_pr %{
    "state" => "closed",
    "merged" => true,
    "number" => 17,
    "base" => %{"ref" => @target, "repo" => %{"full_name" => @repo}},
    "head" => %{"sha" => @head, "repo" => %{"full_name" => @repo}},
    "merge_commit_sha" => @result
  }

  test "accepts only pinned reads under a clean github.com CLI invocation" do
    request = client()

    for path <- [@pr, @branch, @protection, @candidate] do
      assert {:ok, %{}} = request.(:get, path, nil)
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

      assert Enum.drop(args, 9) == [
               "--method",
               "GET",
               "-H",
               "Accept: application/vnd.github+json",
               "-H",
               "X-GitHub-Api-Version: 2022-11-28",
               path
             ]
    end

    for path <- [@pr <> "?per_page=1", @merged, "https://api.github.com" <> @pr, "/repos/other/project/pulls/17", "/user", @pr <> "/.."] do
      assert {:error, :out_of_scope} = request.(:get, path, nil)
    end

    assert {:error, :out_of_scope} = request.(:get, @pr, %{})
    assert {:error, :out_of_scope} = request.(:post, @pr, %{})
    assert {:error, :out_of_scope} = request.(:put, @merge, @merge_body)
    refute_received {:call, _, _, _}
  end

  test "accepts an array only at the exact pinned effective-branch rules read" do
    request = client(reply: fn _ -> {:ok, "[]"} end)
    rules = "/repos/#{@repo}/rules/branches/release%2Fv1.2"
    assert {:ok, []} = request.(:get, rules, nil)
    assert {:error, :unknown} = request.(:get, @protection, nil)
    assert {:error, :out_of_scope} = request.(:get, "/repos/#{@repo}/rules/branches/main", nil)
    assert {:error, :out_of_scope} = request.(:get, rules <> "?per_page=1", nil)
    assert {:error, :out_of_scope} = request.(:put, rules, %{})
  end

  test "allows one exact opt-in merge attempt and never repeats a timed-out write" do
    request = client(allow_merge: true, timeout_ms: 12, reply: fn _ -> {:error, :timeout} end)
    assert {:error, :out_of_scope} = request.(:put, @pr, @merge_body)
    assert {:error, :out_of_scope} = request.(:put, @merge, Map.put(@merge_body, "extra", true))
    assert {:error, :out_of_scope} = request.(:put, @merge, %{@merge_body | "sha" => @result})
    refute_received {:call, _, _, _}
    assert {:error, :timeout} = request.(:put, @merge, @merge_body)
    assert_receive {:call, "/usr/bin/env", args, 12}
    assert Enum.take(args, -5) == [@merge, "-f", "sha=#{@head}", "-f", "merge_method=squash"]
    assert Enum.slice(args, 9, 2) == ["--method", "PUT"]
    assert {:error, :already_attempted} = request.(:put, @merge, @merge_body)
    refute_received {:call, _, _, _}
  end

  test "merge mode adds only one read and permits only the bound merge method" do
    ordinary = client()
    assert {:error, :out_of_scope} = ordinary.(:get, @compare, nil)

    read_only = client(mode: :merge, base: @base)
    assert {:ok, %{}} = read_only.(:get, @compare, nil)
    assert_receive {:call, "/usr/bin/env", args, 5_000}
    assert List.last(args) == @compare
    assert {:error, :out_of_scope} = read_only.(:put, @merge, %{@merge_body | "merge_method" => "merge"})

    writable = client(mode: :merge, base: @base, allow_merge: true)

    for compare <- [
          String.replace(@compare, @base, @result),
          String.replace(@compare, @head, @result),
          String.replace(@compare, "per_page=1", "per_page=2"),
          String.replace(@compare, @repo, "other/project")
        ] do
      assert {:error, :out_of_scope} = writable.(:get, compare, nil)
    end

    assert {:error, :out_of_scope} = writable.(:put, @merge, @merge_body)
    refute_received {:call, _, _, _}
    assert {:ok, %{}} = writable.(:put, @merge, %{@merge_body | "merge_method" => "merge"})
    assert_receive {:call, "/usr/bin/env", args, 5_000}
    assert Enum.take(args, -5) == [@merge, "-f", "sha=#{@head}", "-f", "merge_method=merge"]
    assert {:error, :already_attempted} = writable.(:put, @merge, %{@merge_body | "merge_method" => "merge"})
    refute_received {:call, _, _, _}
  end

  test "allows only an exact matching merged PR to authorize the result commit readback" do
    for guess <- [@closed_pr, put_in(@closed_pr, ["base", "ref"], "main"), %{@closed_pr | "merge_commit_sha" => "bad"}, %{@closed_pr | "number" => 18}] do
      request = client(reply: fn args -> if List.last(args) == @pr, do: {:ok, Jason.encode!(guess)}, else: {:ok, ~s({"ok":true})} end)
      assert {:error, :out_of_scope} = request.(:get, @merged, nil)
      assert {:ok, ^guess} = request.(:get, @pr, nil)

      if guess == @closed_pr do
        assert {:ok, %{"ok" => true}} = request.(:get, @merged, nil)
      else
        assert {:error, :out_of_scope} = request.(:get, @merged, nil)
      end
    end
  end

  test "malformed, oversized, non-object and failed response data are unknown" do
    for value <- [{:ok, "not json"}, {:ok, "[]"}, {:ok, String.duplicate("x", 1_048_577)}, {:error, :refused}] do
      request = client(reply: fn _ -> value end)
      assert {:error, :unknown} = request.(:get, @pr, nil)
    end

    request = client(reply: fn _ -> raise "do not report command errors" end)
    assert {:error, :unknown} = request.(:get, @pr, nil)

    request = client(reply: fn _ -> throw(:unknown) end)
    assert {:error, :unknown} = request.(:get, @pr, nil)
  end

  test "a stopped transport reports an unknown result" do
    {:ok, pid} = OperatorCli.start_link(settings([]))
    request = OperatorCli.transport(pid)
    GenServer.stop(pid)
    assert {:error, :unknown} = request.(:get, @pr, nil)
  end

  test "rejects invalid settings without starting a server" do
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(gh_path: "relative"))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(target: "@{-1}"))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(repository: "github.com/example/project"))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(timeout_ms: 30_001))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(number: 0))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(allow_merge: "true"))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(mode: :merge))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(mode: :merge, base: @head))
    assert {:stop, :invalid_operator_cli_options} = OperatorCli.init(settings(mode: :rebase, base: @base))
  end

  @tag :tmp_dir
  test "the default runner uses an executable without a shell and bounds output and time", %{tmp_dir: dir} do
    executable = Path.join(dir, "fake-gh")
    File.write!(executable, "#!/bin/sh\nprintf '{\"ok\":true}'\n")
    File.chmod!(executable, 0o700)

    live = fn timeout ->
      client(gh_path: executable, timeout_ms: timeout, runner: nil)
    end

    assert {:ok, %{"ok" => true}} = live.(1000).(:get, @pr, nil)
    File.write!(executable, "#!/bin/sh\nexit 3\n")
    assert {:error, :unknown} = live.(1000).(:get, @pr, nil)
    File.write!(executable, "#!/bin/sh\nexec /bin/sleep 0.2\n")
    assert {:error, :timeout} = live.(25).(:get, @pr, nil)
    File.write!(executable, "#!/bin/sh\nexec /usr/bin/yes x\n")
    assert {:error, :unknown} = live.(1000).(:get, @pr, nil)
  end

  defp client(overrides \\ []) do
    observer = self()
    response = Keyword.get(overrides, :reply, fn _ -> {:ok, "{}"} end)

    runner = fn exe, args, ms ->
      send(observer, {:call, exe, args, ms})
      response.(args)
    end

    opts = settings(Keyword.put_new(Keyword.delete(overrides, :reply), :runner, runner))
    {:ok, pid} = start_supervised({OperatorCli, opts}, id: make_ref())
    OperatorCli.transport(pid)
  end

  defp settings(overrides) do
    Keyword.merge([repository: @repo, target: @target, number: 17, head: @head, gh_path: "/test/bin/gh"], overrides)
  end
end
