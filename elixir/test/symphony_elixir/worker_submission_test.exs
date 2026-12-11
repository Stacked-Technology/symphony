defmodule SymphonyElixir.WorkerSubmissionTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema

  @issue %Issue{id: "issue-exact", identifier: "T-41", state: "In Progress", title: "Fixture", dispatchable: true}

  setup do
    root = Path.dirname(Workflow.workflow_file_path())
    workspaces = Path.join(root, "workspaces")
    fake = Path.join(root, "fake-codex")

    File.write!(fake, """
    #!/bin/sh
    n=0
    while IFS= read -r _; do
      n=$((n+1))
      case "$n" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        3) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread"}}}' ;;
        4)
          printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn"}}}'
          printf '%s\\n' '{"method":"turn/completed"}'
          ;;
      esac
    done
    """)

    File.chmod!(fake, 0o700)

    opts = [
      tracker_kind: "memory",
      tracker_active_states: ["In Progress"],
      workspace_root: workspaces,
      codex_command: fake <> " app-server",
      max_turns: 1,
      hook_after_run: "printf 'cleanup\\n' >> events"
    ]

    %{opts: opts, events: Path.join([workspaces, @issue.identifier, "events"])}
  end

  test "a legacy hook-only workflow submits with exact identity before cleanup", %{opts: opts, events: events} do
    configure(opts,
      hook_submit_changeset: ~S(printf '%s/%s\n' "$SYMPHONY_ISSUE_ID" "$SYMPHONY_ISSUE_IDENTIFIER" >> events)
    )

    assert Config.settings!().delivery.mode == :traditional_pr
    assert :ok = run_issue()
    assert File.read!(events) == "issue-exact/T-41\ncleanup\n"
  end

  test "explicit traditional PR and batch PR modes need no local intake hook", %{opts: opts, events: events} do
    for mode <- [:traditional_pr, :batch_pr] do
      configure(opts, delivery_mode: mode)
      assert :ok = Config.validate!()
      assert Config.settings!().delivery.mode == mode
      assert :ok = run_issue()
    end

    assert File.read!(events) == "cleanup\ncleanup\n"
  end

  test "local-first workflow submits before cleanup and rejects an invalid reload", %{opts: opts, events: events} do
    configure(opts, delivery_mode: :local_first)

    assert {:error, {:invalid_workflow_config, "delivery.mode local_first requires hooks.submit_changeset"}} =
             Config.validate!()

    configure(opts, delivery_mode: :local_first, hook_submit_changeset: "printf 'submit\\n' >> events")
    assert :ok = Config.validate!()
    assert Config.settings!().delivery.mode == :local_first
    assert :ok = run_issue()
    assert File.read!(events) == "submit\ncleanup\n"

    configure(opts,
      delivery_mode: :local_first,
      hook_submit_changeset: "exit 1",
      worker_ssh_hosts: ["worker.example"]
    )

    assert {:error, {:invalid_workflow_config, "hooks.submit_changeset requires local workers"}} = Config.validate!()
    assert Config.settings!().worker.ssh_hosts == []
    assert :ok = run_issue()
    assert File.read!(events) == "submit\ncleanup\nsubmit\ncleanup\n"
  end

  test "submit hook cannot inherit coordinator secrets but ordinary cleanup still can", %{opts: opts, events: events} do
    name = "COORDINATOR_TEST_SECRET"
    previous = System.get_env(name)
    on_exit(fn -> restore_env(name, previous) end)
    System.put_env(name, "planted-coordinator-credential")

    configure(opts,
      hook_submit_changeset: ~S(test -z "${COORDINATOR_TEST_SECRET+x}" && printf 'isolated\n' >> events),
      hook_after_run: ~S(test "$COORDINATOR_TEST_SECRET" = planted-coordinator-credential && printf 'cleanup\n' >> events)
    )

    assert :ok = run_issue()
    assert File.read!(events) == "isolated\ncleanup\n"
  end

  test "ordinary workflow and failed attempt never run intake; cleanup still runs", %{opts: opts, events: events} do
    configure(opts, [])
    assert :ok = run_issue()
    assert File.read!(events) == "cleanup\n"

    configure(opts, hook_before_run: "exit 7", hook_submit_changeset: "printf submit >> events")
    assert_raise RuntimeError, ~r/before_run/, fn -> run_issue() end
    assert File.read!(events) == "cleanup\ncleanup\n"
  end

  test "cleanly finished Codex turn does not override a rejected intake", %{opts: opts, events: events} do
    configure(opts, hook_submit_changeset: "exit 17")
    assert_raise RuntimeError, ~r/submit_changeset/, fn -> run_issue() end
    assert File.read!(events) == "cleanup\n"
  end

  test "missing tracker identity and SSH cannot invoke configured intake", %{opts: opts, events: events} do
    configure(opts, hook_submit_changeset: "printf submit >> events")

    assert_raise RuntimeError, ~r/missing_changeset_issue_identity/, fn ->
      AgentRunner.run(%{@issue | id: nil})
    end

    assert File.read!(events) == "cleanup\n"
    settings = Config.settings!()

    assert {:error, {:invalid_workflow_config, _}} =
             Config.validate_settings(%{settings | worker: %{settings.worker | ssh_hosts: ["worker.example"]}})
  end

  test "local-first completion submits exactly once after the existing eligibility refresh", %{
    opts: opts,
    events: events
  } do
    write_completion_fixture(opts, :complete)

    configure(opts, [
      {:max_turns, 20},
      {:delivery_mode, :local_first},
      {:hook_submit_changeset, "echo submit >> events"}
    ])

    assert :ok =
             AgentRunner.run(@issue, nil,
               issue_state_fetcher: fn _ ->
                 send(self(), :refreshed)
                 {:ok, [@issue]}
               end
             )

    assert_received :refreshed
    refute_received :refreshed
    assert File.read!(events) == "submit\ncleanup\n"
  end

  test "local-first turns without a completion signal can continue", %{opts: opts, events: events} do
    write_completion_fixture(opts, :continue)

    configure(opts, [
      {:max_turns, 2},
      {:delivery_mode, :local_first},
      {:hook_submit_changeset, "echo submit >> events"}
    ])

    owner = self()

    assert :ok =
             AgentRunner.run(@issue, nil,
               issue_state_fetcher: fn _ ->
                 send(owner, :refreshed)
                 {:ok, [@issue]}
               end
             )

    assert_received :refreshed
    assert_received :refreshed
    assert File.read!(events) == "submit\ncleanup\n"
  end

  test "completion followed by failed turn does not submit", %{opts: opts, events: events} do
    write_completion_fixture(opts, :fail)

    configure(opts, [
      {:max_turns, 20},
      {:delivery_mode, :local_first},
      {:hook_submit_changeset, "echo submit >> events"}
    ])

    assert_raise RuntimeError, ~r/turn_failed/, fn -> run_issue() end
    assert File.read!(events) == "cleanup\n"
  end

  defp write_completion_fixture(opts, action) do
    [fake, "app-server"] = String.split(Keyword.fetch!(opts, :codex_command), " ")

    result =
      case action do
        :complete ->
          ~S(printf '%s\n' '{"id":80,"method":"item/tool/call","params":{"tool":"symphony_finish_work","arguments":{}}}' '{"id":81,"method":"item/tool/call","params":{"tool":"symphony_finish_work","arguments":{}}}' '{"method":"turn/completed"}')

        :continue ->
          ~S(printf '%s\n' '{"method":"turn/completed"}')

        :fail ->
          ~S(printf '%s\n' '{"id":80,"method":"item/tool/call","params":{"tool":"symphony_finish_work","arguments":{}}}' '{"method":"turn/failed","params":{}}')
      end

    File.write!(fake, """
    #!/bin/sh
    n=0
    while IFS= read -r _; do
      n=$((n+1))
      case "$n" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        3) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread"}}}' ;;
        4) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"first"}}}'; #{result} ;;
        5) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"next"}}}' '{"method":"turn/completed"}' ;;
      esac
    done
    """)
  end

  test "a blank submission hook is rejected in configuration" do
    assert {:error, {:invalid_workflow_config, reason}} =
             Schema.parse(%{"hooks" => %{"submit_changeset" => "    "}})

    assert reason =~ "must not be blank"
  end

  test "delivery.mode rejects unknown, empty and non-string YAML values" do
    for mode <- ["batched", "", false] do
      assert {:error, {:invalid_workflow_config, reason}} = Schema.parse(%{"delivery" => %{"mode" => mode}})
      assert reason =~ "delivery.mode is invalid"
    end
  end

  defp configure(defaults, overrides),
    do: write_workflow_file!(Workflow.workflow_file_path(), Keyword.merge(defaults, overrides))

  defp run_issue,
    do: AgentRunner.run(@issue, nil, issue_state_fetcher: fn [_] -> {:ok, [@issue]} end)
end
