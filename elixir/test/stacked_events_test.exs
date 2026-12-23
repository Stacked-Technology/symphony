defmodule SymphonyElixir.StackedEventsTest do
  use ExUnit.Case, async: false
  alias SymphonyElixir.StackedEvents, as: Events

  test "signs raw bytes and exact timestamp" do
    body = ~s({"event":"symphony.worker_completed"})
    headers = Map.new(Events.signed_headers("synthetic-secret", 123, body))
    expected = :crypto.mac(:hmac, :sha256, "synthetic-secret", "123." <> body) |> Base.encode16(case: :lower)
    assert headers["x-stacked-timestamp"] == "123"
    assert headers["x-stacked-signature"] == "sha256=" <> expected
  end

  test "durable spool retains a failed relay, dedupes and removes only on acknowledgement" do
    spool = Path.join(System.tmp_dir!(), "stacked-test-#{System.unique_integer([:positive])}")
    File.mkdir!(spool)
    on_exit(fn -> File.rm_rf!(spool) end)
    id = String.duplicate("a", 64)
    path = Path.join(spool, id <> ".json")
    assert :ok == Events.persist(spool, "symphony:" <> id, "first")
    assert :ok == Events.persist(spool, "symphony:" <> id, "second")

    assert :ok ==
             Events.flush_file(path, fn body ->
               assert body == "first"
               false
             end)

    assert File.read!(path) == "first"

    assert :ok ==
             Events.flush_file(path, fn body ->
               assert body == "first"
               true
             end)

    refute File.exists?(path)
  end

  test "worker reports exclude source, messages and workspace; lifecycle ID is stable" do
    Process.register(self(), Events)
    entry = %{started_at: ~U[2026-01-01 00:00:00Z], last_codex_message: "private", workspace_path: "/secret"}
    Events.worker(:completed, "issue-123", entry)
    assert_receive {:"$gen_cast", {:event, first}}
    Events.worker(:completed, "issue-123", entry)
    assert_receive {:"$gen_cast", {:event, second}}
    assert first.id == second.id
    assert first.event == "symphony.worker_completed"
    assert Map.keys(first.data) |> Enum.sort() == [:issue_id, :status, :worker_id]
    Events.worker(:blocked, "issue-123", entry)
    assert_receive {:"$gen_cast", {:event, blocked}}
    assert blocked.id != first.id
    assert blocked.event == "symphony.worker_blocked"
  end

  test "only full-to-available transition emits a capacity event" do
    Process.register(self(), Events)
    full = %{max_concurrent_agents: 1, running: %{"x" => %{started_at: ~U[2026-01-01 00:00:00Z]}}}
    idle = %{full | running: %{}}
    Events.capacity(full, full)
    Events.capacity(idle, idle)
    refute_receive {:"$gen_cast", _}, 10
    Events.capacity(full, idle)
    assert_receive {:"$gen_cast", {:event, %{event: "symphony.capacity_available", data: %{status: "available"}}}}
  end

  test "disabled relay is inert and invalid optional configuration cannot prevent startup" do
    assert Events.child_specs(nil) == []
    assert Events.child_specs(:invalid) == []
    assert Events.child_specs([]) == [{Events, []}]
    assert :ignore == Events.init(url: "http://example.test/ingest/symphony")
    assert :ok == Events.worker(:completed, "issue", %{started_at: DateTime.utc_now()})
    assert :ok == Events.worker(:blocked, "private/invalid", %{})
  end

  test "optional relay can spool and flush without network and redacts secret in status" do
    spool = Path.join(System.tmp_dir!(), "stacked-relay-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(spool) end)
    opts = [url: "https://example.test/ingest/symphony", secret: String.duplicate("x", 32), spool: spool]
    assert {:ok, pid} = Events.start_link(opts)
    state = :sys.get_state(pid)
    assert Events.format_status(%{state: state}).state == Map.delete(state, :secret)
    Events.worker(:completed, "issue-456", %{started_at: ~U[2026-02-01 00:00:00Z]})
    :sys.get_state(pid)
    assert [name] = File.ls!(spool)
    assert {:ok, event} = File.read!(Path.join(spool, name)) |> Jason.decode()
    assert event["event"] == "symphony.worker_completed"
    GenServer.stop(pid)
    File.rm_rf!(spool)
    assert {:noreply, ^state} = Events.handle_info(:flush, state)
    assert {:noreply, ^state} = Events.handle_cast({:event, %{event: "unknown"}}, state)
  end

  test "transport acknowledges only a success status and handles errors without throwing" do
    state = %{url: "https://example.test/ingest/symphony", secret: "synthetic"}

    assert Events.send_body(state, "body", fn url, opts ->
             assert url == state.url
             assert opts[:body] == "body"
             assert opts[:raw] == true
             assert opts[:redirect] == false
             assert opts[:retry] == false
             assert opts[:into].({:data, "ignored"}, {nil, nil}) == {:cont, {nil, nil}}
             {:ok, %{status: 204}}
           end)

    refute Events.send_body(state, "body", fn _, _ -> {:ok, %{status: 500}} end)
    refute Events.send_body(state, "body", fn _, _ -> {:error, :timeout} end)
    refute Events.send_body(state, "body", fn _, _ -> raise "synthetic error" end)
    refute Events.send_body(state, "body", fn _, _ -> exit(:synthetic_exit) end)
  end
end
