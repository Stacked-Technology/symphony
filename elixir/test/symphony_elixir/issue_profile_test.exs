defmodule SymphonyElixir.Codex.IssueProfileTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.IssueProfile
  alias SymphonyElixir.Config.Schema

  @normal %{"model" => "pinned-luna", "effort" => "low"}
  @deep %{"model" => "pinned-sol", "effort" => "xhigh", "fast_tier" => "priority"}
  @profiles %{"easy" => @normal, "deep" => @deep}

  test "resolve only mapped Linear labels and an independent, permitted fast label" do
    assert {:ok, settings} = Schema.parse(%{codex: %{label_profiles: @profiles, fast_label: "fast"}})
    resolve = fn labels -> IssueProfile.resolve(%Issue{labels: labels}, "linear", settings.codex) end

    assert {:ok, nil} = resolve.(["unrelated-label"])
    assert {:ok, nil} = IssueProfile.resolve(%Issue{labels: ["deep", "fast"]}, "github", settings.codex)
    assert {:ok, %IssueProfile{model: "pinned-luna", effort: "low", service_tier: "default"}} = resolve.([" EASY "])
    assert {:ok, %IssueProfile{model: "pinned-sol", effort: "xhigh", service_tier: "default"}} = resolve.(["deep"])
    assert {:ok, %IssueProfile{model: "pinned-sol", effort: "xhigh", service_tier: "priority"}} = resolve.(["Deep", " FAST "])
    assert {:error, :fast_requires_codex_profile} = resolve.(["fast"])
    assert {:error, :fast_not_enabled_for_codex_profile} = resolve.(["easy", "fast"])
    assert {:error, :ambiguous_codex_profiles} = resolve.(["easy", "deep"])
  end

  test "configuration rejects aliases, malformed profiles, collisions and dangling fast options" do
    for {profiles, fast} <- [
          {Enum.into(1..65, %{}, &{"label-#{&1}", @normal}), nil},
          {%{"deep" => %{"model" => "omni-latest", "effort" => "high"}}, nil},
          {%{"deep" => %{"model" => "pinned-sol", "effort" => ""}}, nil},
          {%{"deep" => true}, nil},
          {%{"" => @normal}, nil},
          {%{"easy" => @normal, " Easy " => @normal}, nil},
          {@profiles, ""},
          {@profiles, " DEEP "},
          {@profiles, nil},
          {%{"easy" => @normal}, "fast"},
          {%{"deep" => %{@deep | "fast_tier" => "default"}}, "fast"},
          {%{"deep" => Map.put(@deep, "unexpected", true)}, "fast"}
        ] do
      assert {:error, {:invalid_workflow_config, message}} =
               Schema.parse(%{codex: %{label_profiles: profiles, fast_label: fast}})

      assert message =~ "codex.label_profiles"
    end
  end

  @tag :tmp_dir
  test "worker pins model, effort and independent tier across real JSON-RPC turn payloads", %{tmp_dir: root} do
    trace = workflow_fixture(root, "pinned-sol")
    issue = issue([" Deep ", " FAST "])
    owner = self()

    refresh = fn [id] ->
      assert id == issue.id

      ref =
        if Process.get(:profile_has_refreshed) do
          %{issue | state: "Done"}
        else
          Process.put(:profile_has_refreshed, true)
          send(owner, :profile_labels_changed)
          %{issue | labels: ["easy"]}
        end

      {:ok, [ref]}
    end

    assert :ok = AgentRunner.run(issue, nil, issue_state_fetcher: refresh)
    assert_received :profile_labels_changed
    assert [thread, first, second] = requests(trace)
    assert %{"method" => "thread/start", "params" => %{"model" => "pinned-sol", "allowProviderModelFallback" => false}} = thread

    for turn <- [first, second] do
      assert %{"method" => "turn/start", "params" => params} = turn
      assert %{"model" => "pinned-sol", "effort" => "xhigh", "serviceTierForTurn" => "priority"} = params
    end
  end

  @tag :tmp_dir
  test "default workers send no overrides; tagged workers require confirmed model and explicit standard tier", %{tmp_dir: root} do
    trace = workflow_fixture(root, "pinned-sol")

    assert :ok = AgentRunner.run(issue([]), nil, issue_state_fetcher: fn _ -> {:ok, []} end)
    assert [legacy_thread, legacy_turn] = requests(trace)
    refute Map.has_key?(legacy_thread["params"], "model")
    refute Map.has_key?(legacy_thread["params"], "allowProviderModelFallback")
    assert %{} == Map.take(legacy_turn["params"], ["model", "effort", "serviceTierForTurn"])

    File.rm!(trace)
    assert :ok = AgentRunner.run(issue(["deep"]), nil, issue_state_fetcher: fn _ -> {:ok, []} end)
    assert [_, %{"params" => %{"serviceTierForTurn" => "default", "effort" => "xhigh"}}] = requests(trace)

    File.rm!(trace)

    assert_raise RuntimeError, ~r/codex_model_not_confirmed.*pinned-luna/, fn ->
      AgentRunner.run(issue(["easy"]), nil, issue_state_fetcher: fn _ -> flunk("turn was not authorized") end)
    end

    assert [%{"method" => "thread/start"}] = requests(trace)
    File.rm!(trace)

    assert_raise RuntimeError, ~r/ambiguous_codex_profiles/, fn -> AgentRunner.run(issue(["easy", "deep"])) end
    assert_raise RuntimeError, ~r/fast_requires_codex_profile/, fn -> AgentRunner.run(issue(["fast"])) end
    assert_raise RuntimeError, ~r/fast_not_enabled_for_codex_profile/, fn -> AgentRunner.run(issue(["easy", "fast"])) end
    refute File.exists?(trace)
  end

  defp workflow_fixture(root, reported_model) do
    executable = Path.join(root, "fake-app-server")
    trace = Path.join(root, "trace")

    File.write!(executable, """
    #!/bin/sh
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "#{trace}"
      case "$line" in
        *'"method":"initialize"'*) printf '%s\n' '{"id":1,"result":{}}' ;;
        *'"method":"thread/start"'*)
          printf '%s\n' '{"id":2,"result":{"thread":{"id":"thread"},"model":"#{reported_model}"}}' ;;
        *'"method":"turn/start"'*)
          printf '%s\n' '{"id":3,"result":{"turn":{"id":"turn"}}}' '{"method":"turn/completed"}' ;;
      esac
    done
    """)

    File.chmod!(executable, 0o700)
    path = Workflow.workflow_file_path()

    write_workflow_file!(path,
      tracker_kind: "linear",
      tracker_api_token: "test-token",
      tracker_project_slug: "test-project",
      workspace_root: Path.join(root, "workspaces"),
      codex_command: "'#{executable}' app-server",
      max_turns: 3
    )

    profiles = """
    codex:
      label_profiles:
        easy:
          model: pinned-luna
          effort: low
        deep:
          model: pinned-sol
          effort: xhigh
          fast_tier: priority
      fast_label: fast
    """

    File.write!(path, String.replace(File.read!(path), "codex:\n", profiles))
    assert :ok = Config.validate!()
    trace
  end

  defp issue(labels) do
    %Issue{id: "one", identifier: "PR-1", title: "Code task", state: "In Progress", dispatchable: true, labels: labels}
  end

  defp requests(trace) do
    trace
    |> File.stream!([], :line)
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&(&1["method"] in ["thread/start", "turn/start"]))
  end
end
