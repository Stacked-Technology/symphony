defmodule SymphonyElixir.OperatorBlockersTest do
  use SymphonyElixir.TestSupport
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.OperatorBlockers

  setup do
    base = Path.join(System.tmp_dir!(), "operator-blockers-#{System.unique_integer([:positive])}")
    dir = Path.join(base, "operator")
    root = Path.join(base, "workspaces")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)
    %{base: base, dir: dir, root: root}
  end

  test "only accepts bounded categorized actions without URLs or codes in link form" do
    assert {:ok, %{category: "decision", action: "Confirm the shipping schedule"}} =
             OperatorBlockers.parse(%{"category" => "decision", "action" => " Confirm the shipping schedule "})

    for report <- [
          %{"category" => "decision", "action" => "https://example.com"},
          %{"category" => "decision", "action" => "   "},
          %{"category" => "decision", "action" => String.duplicate("a", 181)},
          %{"category" => "invalid", "action" => "Valid words"},
          %{"category" => "environment", "action" => "Valid words", "scope" => "other-issue"}
        ] do
      assert :error = OperatorBlockers.parse(report)
    end
  end

  test "private journal survives restart and rejects project, unreadable, and damaged storage", %{base: base, dir: dir, root: root} do
    assert {:ok, canonical, %{}} = OperatorBlockers.open(dir, root)
    assert {:error, :invalid_blocker_directory} = OperatorBlockers.open(root, root)
    assert {:error, :invalid_blocker_directory} = OperatorBlockers.open(Path.join(base, "missing"), root)

    File.chmod!(dir, 0o755)
    assert {:error, :invalid_blocker_directory} = OperatorBlockers.open(dir, root)
    File.chmod!(dir, 0o700)
    File.write!(Path.join(dir, "README"), "Ignored file")

    assert {:ok, record} = OperatorBlockers.put(canonical, "a", "EX-1", %{category: "permission", action: "Allow read-only logs"})
    assert {:ok, ^canonical, %{"a" => ^record}} = OperatorBlockers.open(dir, root)
    refute OperatorBlockers.cleared?(canonical, record)
    refute OperatorBlockers.cleared?(Path.join(base, "missing"), record)

    File.write!(Path.join(dir, record.blocker_id <> ".json"), "{broken")
    assert {:error, :invalid_blocker_record} = OperatorBlockers.open(dir, root)
    assert :ok = OperatorBlockers.discard(canonical, record)
    assert :ok = OperatorBlockers.discard(canonical, record)
    assert OperatorBlockers.cleared?(canonical, record)
    assert {:ok, ^canonical, %{}} = OperatorBlockers.open(dir, root)
    assert {:error, :enoent} = OperatorBlockers.put(Path.join(base, "missing"), "a", "EX-1", %{category: "other", action: "Check setup"})
  end

  test "a worker can report a category through the app-server tool and stop its turn", %{base: base, dir: dir, root: root} do
    workspace = Path.join(root, "EX-1")
    File.mkdir_p!(workspace)
    fake = Path.join(base, "fake-codex")

    File.write!(fake, """
    #!/bin/sh
    count=0
    while IFS= read -r line; do
      count=$((count + 1))
      case "$count" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        2) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-88"}}}' ;;
        3) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-88"}}}' ;;
        4) printf '%s\\n' '{"id":40,"method":"item/tool/call","params":{"tool":"symphony_report_blocker","arguments":{"category":"authentication","action":"https://example.invalid"}}}' ;;
        5) printf '%s\\n' '{"id":41,"method":"item/tool/call","params":{"tool":"symphony_report_blocker","arguments":{"category":"authentication","action":"Refresh read-only sign-in"}}}' ;;
        *) exit 0 ;;
      esac
    done
    """)

    File.chmod!(fake, 0o755)

    path = Workflow.workflow_file_path()
    write_workflow_file!(path, workspace_root: root, codex_command: "#{fake} app-server")
    File.write!(path, String.replace(File.read!(path), "agent:", "agent:\n  blocker_store_path: #{dir}", global: false))
    assert :ok = WorkflowStore.force_reload()
    assert Enum.any?(DynamicTool.bind().tool_specs, &(&1["name"] == "symphony_report_blocker"))

    issue = %Issue{id: "tool-issue", identifier: "EX-1", state: "Todo"}

    report = fn args ->
      send(self(), {:filed, args})
      :ok
    end

    assert {:error, :operator_blocked} = AppServer.run(workspace, "Work on this issue", issue, report_blocker: report)
    assert_received {:filed, %{category: "authentication", action: "Refresh read-only sign-in"}}
    refute_received {:filed, _}
  end

  test "only the claimed worker can park an issue; the next process restores and clears it", %{dir: dir, root: root} do
    path = Workflow.workflow_file_path()
    write_workflow_file!(path, tracker_kind: "memory", workspace_root: root)
    File.write!(path, String.replace(File.read!(path), "agent:", "agent:\n  blocker_store_path: #{dir}", global: false))
    assert :ok = WorkflowStore.force_reload()

    name = Module.concat(__MODULE__, :Queue)
    {:ok, server} = Orchestrator.start_link(name: name)
    owner = self()
    issue = %Issue{id: "sealed-issue", identifier: "EX-787", state: "Todo"}

    worker =
      spawn(fn ->
        receive do
          :report ->
            report = %{category: "authentication", action: "Refresh the read-only session"}
            send(owner, {:report, GenServer.call(server, {:report_operator_blocker, issue.id, report})})
            send(owner, {:duplicate, GenServer.call(server, {:report_operator_blocker, issue.id, report})})
        end

        receive do
          :finish -> :ok
        end
      end)

    ref = make_ref()

    :sys.replace_state(server, fn state ->
      entry = %{
        pid: worker,
        ref: ref,
        issue: issue,
        identifier: issue.identifier,
        session_id: nil,
        started_at: DateTime.utc_now()
      }

      %{state | running: %{issue.id => entry}, claimed: MapSet.new([issue.id])}
    end)

    assert {:error, :blocker_not_recorded} = GenServer.call(server, {:report_operator_blocker, issue.id, %{}})
    send(worker, :report)
    # The worker must sync the record to disk before acknowledging it.
    assert_receive {:report, :ok}, 1_000
    assert_receive {:duplicate, {:error, :blocker_not_recorded}}, 1_000
    send(worker, :finish)
    send(server, {:DOWN, ref, :process, worker, :normal})

    assert %{running: [], blocked: [%{operator_action: %{blocker_id: id, category: "authentication"}}]} =
             Orchestrator.snapshot(name, 1000)

    assert :ok = GenServer.stop(server)
    {:ok, restarted} = Orchestrator.start_link(name: name)

    assert %{blocked: [%{identifier: "EX-787", operator_action: %{blocker_id: ^id}}]} =
             Orchestrator.snapshot(name, 1000)

    assert :ok = File.rm(Path.join(dir, id <> ".json"))
    send(restarted, :run_poll_cycle)
    assert %{blocked: []} = Orchestrator.snapshot(name, 1000)
    assert :ok = GenServer.stop(restarted)
  end
end
