defmodule SymphonyElixir.WorkTimeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  alias SymphonyElixir.WorkTime

  @moduletag :tmp_dir

  test "off by default and does not record timeouts or missing turn completion", %{tmp_dir: dir} do
    disabled = WorkTime.start(nil, false)
    assert disabled == nil
    assert :ok = WorkTime.finish(disabled, %{}, "thread", "turn", {:ok, :turn_completed, "completed"})
    assert :ok = WorkTime.finish(WorkTime.start(dir, false), %{}, "thread", "turn", {:error, :turn_timeout})
    assert File.ls!(dir) == []
  end

  test "each terminal turn has one durable receipt, without prompts or error payloads", %{tmp_dir: dir} do
    issue = %{id: "issue-id", identifier: "TEAM-1", title: "Test task", description: "private"}
    timer = {dir, ~U[2026-12-04 00:00:00Z], System.monotonic_time(:millisecond) - 1250, false}
    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-1", {:ok, :turn_completed, "completed"})
    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-1", {:error, {:turn_failed, "duplicate"}})
    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-2", {:ok, :turn_completed, "failed"})
    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-3", {:ok, :turn_completed, "interrupted"})
    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-4", {:error, {:approval_required, "private"}})

    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-5", {:error, {:turn_failed, "private"}})
    assert :ok = WorkTime.finish(timer, issue, "thread", "turn-6", {:error, {:turn_cancelled, nil}})

    receipts =
      dir
      |> File.ls!()
      |> Enum.map(fn file ->
        assert String.ends_with?(file, ".json")
        Path.join(dir, file) |> File.read!() |> Jason.decode!()
      end)
      |> Enum.sort_by(& &1["turn_id"])

    assert Enum.map(receipts, & &1["outcome"]) == ["completed", "failed", "cancelled", "approval_required", "failed", "cancelled"]

    assert Enum.all?(receipts, fn receipt ->
             receipt["issue_identifier"] == "TEAM-1" and receipt["issue_id"] == "issue-id" and
               receipt["issue_title"] == "Test task" and receipt["active_ms"] >= 1250 and not String.contains?(Jason.encode!(receipt), "private")
           end)
  end

  test "full task details require separate opt-in", %{tmp_dir: dir} do
    issue = %{id: "issue-id", title: "Client task", description: "Original scope", labels: ["client"], native_ref: %{token: "not logged"}}

    assert :ok = WorkTime.finish(WorkTime.start(dir, true), issue, "thread", "turn", {:ok, :turn_completed, "completed"})
    assert [file] = File.ls!(dir)
    data = Path.join(dir, file) |> File.read!() |> Jason.decode!()
    assert data["issue_details"] == %{"description" => "Original scope", "labels" => ["client"]}
    assert WorkTime.start(nil, true) == nil
  end

  test "unavailable storage does not change the turn outcome", %{tmp_dir: dir} do
    file = Path.join(dir, "not-a-directory")
    File.write!(file, "unchanged")

    assert capture_log(fn ->
             assert :ok = WorkTime.finish(WorkTime.start(file, false), %{}, "thread", "turn", {:ok, :turn_completed, "completed"})
           end) =~ "Could not write a Codex turn timing receipt"

    assert File.read!(file) == "unchanged"
  end
end
