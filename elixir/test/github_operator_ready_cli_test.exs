defmodule SymphonyElixir.GitHub.OperatorReadyCliTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.{OperatorMarkReady, OperatorReadyCli}

  @repo "example/project"
  @target "release/integration"
  @namespace "operators/ready"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @candidate %{repository: @repo, target: @target, base: @base, head: @head, tree: @tree, number: 7}
  @settings %{repository: @repo, target: @target, candidate_namespace: @namespace, actor_id: 42}
  @opts Map.to_list(Map.merge(@settings, @candidate)) ++ [gh_path: "/test/bin/gh"]
  @variables %{"owner" => "example", "name" => "project", "number" => 7}
  @node "PR_owner_batch"
  @pull %{
    "id" => @node,
    "number" => 7,
    "state" => "OPEN",
    "isDraft" => true,
    "baseRefName" => @target,
    "baseRefOid" => @base,
    "headRefName" => "#{@namespace}/#{@head}",
    "headRefOid" => @head,
    "author" => %{"databaseId" => 42},
    "headRepository" => %{"nameWithOwner" => @repo}
  }

  setup do
    # Capture the exact documents through the real consuming operator, so the
    # test detects any drift in either direction.
    read = fn _ -> {:ok, %{candidate: @candidate, current_base: @base, state: :draft}} end

    graphql = fn doc, vars ->
      send(self(), {doc, vars})
      {:ok, doc(@pull)}
    end

    assert {:error, :unknown} == OperatorMarkReady.run(@settings, @candidate, %{read: read, graphql: graphql})
    assert_received {"query SymphonyDraftIdentity" <> _ = query, @variables}
    assert_received {"mutation SymphonyMarkExactDraftReady" <> _ = mutation, %{"id" => @node}}
    %{query: query, mutation: mutation}
  end

  test "exact readonly query, no environment credentials or broad requests", %{query: query, mutation: mutation} do
    call = client([], fn _ -> json(doc(@pull)) end)
    assert {:error, :out_of_scope} = call.(query <> " extra", @variables)
    assert {:error, :out_of_scope} = call.(query, %{@variables | "number" => 8})
    assert {:ok, _} = call.(query, @variables)
    assert_receive {:cli, "/usr/bin/env", args, 5000}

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
             "POST",
             "graphql",
             "--raw-field",
             "query=#{query}",
             "--raw-field",
             "name=project",
             "--field",
             "number=7",
             "--raw-field",
             "owner=example"
           ]

    assert {:error, :out_of_scope} = call.(mutation, %{"id" => @node})
    refute_received {:cli, _, _, _}
  end

  test "one exact mutation after actor verification; no retries after ambiguity", %{query: query, mutation: mutation} do
    query_arg = "query=#{query}"
    mutation_arg = "query=#{mutation}"

    call =
      client([allow_mark_ready: true], fn args ->
        case Enum.drop(args, 9) do
          ["--method", "GET", "/user"] -> json(%{"id" => 42})
          ["--method", "POST", "graphql", "--raw-field", ^query_arg | _] -> json(doc(@pull))
          ["--method", "POST", "graphql", "--raw-field", ^mutation_arg, "--raw-field", "id=" <> @node] -> {:error, :timeout}
        end
      end)

    assert {:error, :out_of_scope} = call.(mutation, %{"id" => @node})
    assert {:ok, _} = call.(query, @variables)
    assert {:error, :out_of_scope} = call.(mutation, %{"id" => @node, "extra" => 1})
    assert {:error, :out_of_scope} = call.(mutation, %{"id" => "other"})
    assert {:error, :timeout} = call.(mutation, %{"id" => @node})
    assert {:error, :already_attempted} = call.(mutation, %{"id" => @node})
    assert_receive {:cli, _, query_args, _}
    assert Enum.at(query_args, 13) == "query=#{query}"
    assert_receive {:cli, _, user_args, _}
    assert List.last(user_args) == "/user"
    assert_receive {:cli, _, mutate_args, _}
    assert List.last(mutate_args) == "id=#{@node}"
    refute_received {:cli, _, _, _}
  end

  test "foreign, malformed or partial draft proof and wrong session cannot write", %{query: query, mutation: mutation} do
    for response <- [
          json(doc(%{@pull | "id" => "bad id"})),
          json(doc(%{@pull | "headRefOid" => String.duplicate("d", 40)})),
          json(Map.put(doc(@pull), "errors", [%{}])),
          {:ok, "42"},
          {:ok, "malformed"}
        ] do
      call = client([allow_mark_ready: true], fn _ -> response end)
      _ = call.(query, @variables)
      assert_receive {:cli, _, _, _}
      assert {:error, :out_of_scope} = call.(mutation, %{"id" => @node})
      refute_received {:cli, _, _, _}
    end

    for {response, expected} <- [{json(%{"id" => 9}), :identity_unverified}, {{:error, :timeout}, :timeout}] do
      call =
        client([allow_mark_ready: true], fn args ->
          if List.last(args) == "/user", do: response, else: json(doc(@pull))
        end)

      assert {:ok, _} = call.(query, @variables)
      assert {:error, ^expected} = call.(mutation, %{"id" => @node})
      assert_receive {:cli, _, _, _}
      assert_receive {:cli, _, args, _}
      assert List.last(args) == "/user"
      refute_received {:cli, _, _, _}
    end
  end

  test "invalid settings, thrown failure and closed transport fail without network", %{query: query} do
    for opts <- [
          Keyword.delete(@opts, :number),
          Keyword.delete(@opts, :tree),
          Keyword.put(@opts, :repository, "../wrong"),
          Keyword.put(@opts, :gh_path, "relative")
        ] do
      assert {:stop, :invalid_operator_ready_cli_options} = OperatorReadyCli.init(opts)
    end

    assert {:error, :unknown} = client([], fn _ -> throw(:unavailable) end).(query, @variables)
    {:ok, pid} = OperatorReadyCli.start_link(@opts)
    GenServer.stop(pid)
    assert {:error, :unknown} = OperatorReadyCli.transport(pid).(query, @variables)
  end

  @tag :tmp_dir
  test "actual default port runner clamps runtime and output with local executable", %{query: query, tmp_dir: dir} do
    exe = Path.join(dir, "fixture")

    run = fn script, timeout ->
      File.write!(exe, script)
      File.chmod!(exe, 0o700)
      client([gh_path: exe, timeout_ms: timeout], nil).(query, @variables)
    end

    assert {:ok, %{}} = run.("#!/bin/sh\nprintf '{}'", 1000)
    assert {:error, :unknown} = run.("#!/bin/sh\nexit 3", 1000)
    assert {:error, :timeout} = run.("#!/bin/sh\nexec /bin/sleep 0.2", 25)
    assert {:error, :unknown} = run.("#!/bin/sh\nexec /usr/bin/yes x", 1000)
  end

  defp doc(pull), do: %{"data" => %{"repository" => %{"nameWithOwner" => @repo, "pullRequest" => pull}}}
  defp json(data), do: {:ok, Jason.encode!(data)}

  defp client(opts, respond) do
    owner = self()

    runner = fn exe, args, timeout ->
      send(owner, {:cli, exe, args, timeout})
      respond.(args)
    end

    opts = Keyword.merge(@opts, if(respond, do: Keyword.put(opts, :runner, runner), else: opts))
    pid = start_supervised!({OperatorReadyCli, opts}, id: make_ref())
    OperatorReadyCli.transport(pid)
  end
end
