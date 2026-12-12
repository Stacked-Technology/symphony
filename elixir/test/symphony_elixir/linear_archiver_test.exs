defmodule SymphonyElixir.LinearArchiverTest do
  use SymphonyElixir.TestSupport
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Archiver

  @now ~U[2026-12-03 12:00:00Z]
  @cutoff "2026-11-30T12:00:00Z"
  @tracker %{kind: "linear", archive_after_minutes: 4320, endpoint: "https://api.linear.app/graphql", project_slug: "example", api_key: "read"}

  test "archive policy defaults off and validates the delay" do
    assert {:ok, cfg} = Schema.parse(%{tracker: %{kind: "linear"}})
    assert cfg.tracker.archive_after_minutes == nil
    assert {:ok, cfg} = Schema.parse(%{tracker: %{kind: "linear", archive_after_minutes: 4320}})
    assert cfg.tracker.archive_after_minutes == 4320
    assert {:error, _} = Schema.parse(%{tracker: %{kind: "linear", archive_after_minutes: 0}})
    assert {:error, _} = Schema.parse(%{tracker: %{kind: "linear", archive_after_minutes: -1}})
  end

  test "off and other trackers never request anything" do
    request = fn _, _, _ -> flunk("unexpected request") end
    assert :ok = Archiver.sweep(%{@tracker | archive_after_minutes: nil}, nil, @now, request)
    assert :ok = Archiver.sweep(%{@tracker | kind: "github"}, nil, @now, request)
    assert {:error, :unsupported_scope} = Archiver.sweep(%{@tracker | endpoint: "https://other.example/graphql"}, "write", @now, request)
  end

  test "paginates and archives only exact terminal leaves old enough, using the coordinator token" do
    good = issue("done")

    cases = %{
      "done" => good,
      "cancel" => issue("cancel", "canceled"),
      "open" => put_in(issue("open"), ["state", "type"], "started"),
      "duplicate" => put_in(issue("duplicate"), ["state", "type"], "duplicate"),
      "reopened" => put_in(issue("reopened"), ["history", "nodes"], [%{"toStateId" => "s", "createdAt" => "2026-12-03T10:00:00Z"}]),
      "parent" => put_in(issue("parent"), ["children", "nodes"], [%{"id" => "any-child"}]),
      "moved" => put_in(issue("moved"), ["project", "slugId"], "other"),
      "archived" => put_in(issue("archived"), ["archivedAt"], @cutoff),
      "unknown" => put_in(issue("unknown"), ["history"], %{"nodes" => [], "pageInfo" => %{"hasNextPage" => true}}),
      "missing" => Map.delete(issue("missing"), "completedAt")
    }

    request = fn q, vars, tracker ->
      assert tracker.api_key == "write"

      cond do
        q =~ "ArchiveCandidates" ->
          assert vars.cutoff == @cutoff
          assert vars.project == "example"

          case vars.after do
            nil -> page(["done", "open", "duplicate", "reopened"], "next")
            "next" -> page(["cancel", "parent", "moved", "archived", "unknown", "missing", "done"], nil)
          end

        q =~ "ArchiveCheck" ->
          {:ok, %{"data" => %{"issue" => Map.fetch!(cases, vars.id)}}}

        q =~ "ArchiveTerminal" ->
          assert q =~ "trash: false"
          send(self(), {:archived, vars.id})
          {:ok, %{"data" => %{"issueArchive" => %{"success" => true, "entity" => %{"id" => vars.id, "archivedAt" => DateTime.to_iso8601(@now)}}}}}
      end
    end

    assert :ok = Archiver.sweep(@tracker, "write", @now, request)
    assert_received {:archived, "done"}
    assert_received {:archived, "cancel"}
    refute_received {:archived, _}
  end

  test "GraphQL errors stop the sweep before mutation" do
    req = fn _, _, _ -> {:ok, %{"errors" => [%{"message" => "read failed"}]}} end
    assert {:error, :list_failed} = Archiver.sweep(@tracker, nil, @now, req)
  end

  test "worker status does not expose its archive credential" do
    assert %{state: :redacted, message: :sweep} = Archiver.format_status(%{state: "secret", message: :sweep})
  end

  @tag :tmp_dir
  test "runtime sweep reads hot workflow settings and uses the real client transport", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    path = Workflow.workflow_file_path()
    write_workflow_file!(path, work_time_log_dir: dir)
    File.write!(path, File.read!(path) |> String.replace("tracker:", "tracker:\n  archive_after_minutes: 4320\n  archive_done_state_id: exact", global: false))
    assert :ok = WorkflowStore.force_reload()
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    owner = self()

    for {body, expected, status} <- [
          {%{"data" => %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}}, "", "verified_empty"},
          {%{"errors" => [%{"message" => "no access"}]}, "could not be verified", "failed"}
        ] do
      Req.default_options(
        plug: fn conn ->
          send(owner, {:transport, conn.host, Plug.Conn.get_req_header(conn, "authorization")})
          conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.send_resp(200, Jason.encode!(body))
        end
      )

      started = DateTime.utc_now()
      log = capture_log(fn -> assert {:noreply, "write"} = Archiver.handle_info(:sweep, "write") end)
      assert log =~ expected
      assert_received {:transport, "api.linear.app", ["write"]}
      assert %{"status" => ^status, "checked_at" => checked} = dir |> Path.join(".archive-poll") |> File.read!() |> Jason.decode!()
      assert {:ok, timestamp, 0} = DateTime.from_iso8601(checked)
      assert DateTime.compare(timestamp, started) != :lt
      assert DateTime.compare(timestamp, DateTime.utc_now()) != :gt
    end
  end

  test "missing authorization, malformed pagination, and repeated cursors fail closed" do
    assert {:error, :missing_token} =
             Archiver.sweep(%{@tracker | api_key: nil}, nil, @now, fn _, _, _ -> flunk("unexpected request") end)

    for cursor <- ["", "repeated"] do
      request = fn q, _, _ ->
        assert q =~ "ArchiveCandidates"
        {:ok, %{"data" => %{"issues" => %{"nodes" => [nil], "pageInfo" => %{"hasNextPage" => true, "endCursor" => cursor}}}}}
      end

      assert {:error, :invalid_cursor} = Archiver.sweep(@tracker, nil, @now, request)
    end
  end

  test "inconsistent state history and invalid timestamps are not archived" do
    old_transition = %{"toStateId" => "other", "createdAt" => @cutoff}

    cases = %{
      "bad-date" => put_in(issue("bad-date"), ["completedAt"], "not a date"),
      "bad-state" => put_in(issue("bad-state"), ["history", "nodes"], [old_transition]),
      "born-terminal" => put_in(issue("born-terminal"), ["history", "nodes"], [])
    }

    request = fn q, vars, _ ->
      cond do
        q =~ "ArchiveCandidates" ->
          page(Map.keys(cases), nil)

        q =~ "ArchiveCheck" ->
          {:ok, %{"data" => %{"issue" => Map.fetch!(cases, vars.id)}}}

        q =~ "ArchiveTerminal" ->
          assert vars.id == "born-terminal"
          archive_reply(%{"id" => vars.id, "archivedAt" => @cutoff})
      end
    end

    assert :ok = Archiver.sweep(@tracker, nil, @now, request)
  end

  test "bounds batch size and checks archive response identity" do
    ids = Enum.map(1..30, &Integer.to_string/1)

    request = fn q, vars, _ ->
      cond do
        q =~ "ArchiveCandidates" ->
          page(ids, nil)

        q =~ "ArchiveCheck" ->
          {:ok, %{"data" => %{"issue" => issue(vars.id)}}}

        q =~ "ArchiveTerminal" ->
          send(self(), :archived)
          archive_reply(%{"id" => vars.id, "archivedAt" => @cutoff})
      end
    end

    assert :ok = Archiver.sweep(@tracker, nil, @now, request)
    for _ <- 1..25, do: assert_received(:archived)
    refute_received :archived
  end

  test "re-reads an empty mutation entity, rejects a mismatched or failed mutation" do
    for {reply, reread, expected} <- [
          {archive_reply(nil), @cutoff, :ok},
          {archive_reply(nil), nil, {:error, :archive_not_verified}},
          {archive_reply(%{"id" => "other", "archivedAt" => @cutoff}), nil, {:error, :archive_not_verified}},
          {{:ok, %{"errors" => [%{"message" => "forbidden"}]}}, nil, {:error, :archive_failed}}
        ] do
      request = fn q, _, _ ->
        cond do
          q =~ "ArchiveCandidates" ->
            page(["x"], nil)

          q =~ "ArchiveTerminal" ->
            send(self(), :attempted)
            reply

          q =~ "ArchiveCheck" ->
            archived =
              receive do
                :attempted -> reread
              after
                0 -> nil
              end

            {:ok, %{"data" => %{"issue" => put_in(issue("x"), ["archivedAt"], archived)}}}
        end
      end

      assert expected == Archiver.sweep(@tracker, nil, @now, request)

      receive do
        :attempted -> :ok
      after
        0 -> :ok
      end
    end
  end

  test "an unavailable final issue read prevents any archive" do
    request = fn q, _, _ ->
      if q =~ "ArchiveCandidates", do: page(["x"], nil), else: {:error, :unavailable}
    end

    assert {:error, :check_failed} = Archiver.sweep(@tracker, nil, @now, request)
  end

  test "exact Done scopes every page to the state ID and completion cutoff" do
    tracker = Map.put(@tracker, :archive_done_state_id, "d")

    request = fn query, vars, _ ->
      assert query =~ "state: {id: {eq: $state}}"
      assert query =~ "completedAt: {lte: $cutoff}"
      refute query =~ "canceledAt"
      assert %{project: "example", state: "d", cutoff: @cutoff} = vars
      if vars.after == nil, do: page([], "more"), else: page([], nil)
    end

    assert :ok = Archiver.sweep(tracker, "write", @now, request)
  end

  @tag :tmp_dir
  test "a private exact Done poll distinguishes a verified empty list from a failed refresh", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    tracker = Map.merge(@tracker, %{archive_done_state_id: "private-state", time_dir: dir})
    poll = Path.join(dir, ".archive-poll")
    empty = fn _, _, _ -> page([], nil) end
    assert :ok = Archiver.sweep(%{tracker | archive_after_minutes: nil}, "write", @now, empty)
    assert :ok = Archiver.sweep(%{tracker | archive_done_state_id: nil}, "write", @now, empty)
    refute File.exists?(poll)

    assert :ok = Archiver.sweep(tracker, "write", @now, empty)
    first = File.lstat!(poll)
    assert Bitwise.band(first.mode, 0o777) == 0o600
    expected = %{"checked_at" => DateTime.to_iso8601(@now), "status" => "verified_empty", "candidate_count" => 0, "archived_count" => 0}
    assert Jason.decode!(File.read!(poll)) == expected

    later = DateTime.add(@now, 300)
    failed = fn _, _, _ -> {:error, {:invalid, "private detail"}} end
    assert {:error, :list_failed} = Archiver.sweep(tracker, "write", later, failed)
    assert Jason.decode!(File.read!(poll)) == %{expected | "checked_at" => DateTime.to_iso8601(later), "status" => "failed", "candidate_count" => nil}
    refute first.inode == File.lstat!(poll).inode
    assert File.ls!(dir) == [".archive-poll"]
    assert Path.wildcard(Path.join(dir, "*.json"), match_dot: true) == []

    malformed = fn _, _, _ -> page([nil], nil) end
    assert :ok = Archiver.sweep(tracker, "write", @now, malformed)
    assert %{"status" => "failed", "candidate_count" => nil} = Jason.decode!(File.read!(poll))
  end

  @tag :tmp_dir
  test "poll publication never follows links or repairs unsafe paths", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    tracker = Map.merge(@tracker, %{archive_done_state_id: "s", time_dir: dir})
    poll = Path.join(dir, ".archive-poll")
    outside = Path.join(dir, "unrelated")
    File.write!(outside, "unchanged")
    File.chmod!(outside, 0o640)
    File.ln_s!(outside, poll)
    empty = fn _, _, _ -> page([], nil) end
    assert :ok = Archiver.sweep(tracker, "write", @now, empty)
    assert File.read_link!(poll) == outside
    assert File.read!(outside) == "unchanged"
    assert Bitwise.band(File.lstat!(outside).mode, 0o777) == 0o640
    File.rm!(poll)
    File.write!(poll, "not a private poll")
    File.chmod!(poll, 0o644)
    assert :ok = Archiver.sweep(tracker, "write", @now, empty)
    assert File.read!(poll) == "not a private poll"
    assert Bitwise.band(File.lstat!(poll).mode, 0o777) == 0o644
    File.rm!(poll)
    alias_path = Path.join(dir, "linked")
    File.ln_s!(dir, alias_path)
    assert :ok = Archiver.sweep(%{tracker | time_dir: alias_path}, "write", @now, empty)
    refute File.exists?(poll)
    File.chmod!(dir, 0o750)
    assert :ok = Archiver.sweep(tracker, "write", @now, empty)
    refute File.exists?(poll)
    assert Bitwise.band(File.lstat!(dir).mode, 0o777) == 0o750
  end

  @tag :tmp_dir
  test "a conflicting time receipt holds just that issue across sweeps", %{tmp_dir: dir} do
    tracker = Map.merge(@tracker, %{archive_done_state_id: "s", time_dir: dir})
    [blocked, ready] = MapSet.to_list(MapSet.new(["first", "second"]))
    key = :crypto.hash(:sha256, Jason.encode!([blocked, @cutoff])) |> Base.encode16(case: :lower)
    path = Path.join([dir, "intervals", key <> ".json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "existing")

    request = fn q, vars, _ ->
      cond do
        q =~ "ArchiveCandidates" ->
          page([blocked, ready], nil)

        q =~ "ArchiveCheck" ->
          data =
            Map.merge(issue(vars.id), %{
              "identifier" => "EX-2",
              "stateHistory" => %{"nodes" => [%{"stateId" => "s", "startedAt" => @cutoff, "endedAt" => nil}]}
            })

          {:ok, %{"data" => %{"issue" => data}}}

        q =~ "ArchiveTerminal" ->
          assert vars.id == ready
          send(self(), :independent_archive)
          archive_reply(%{"id" => ready, "archivedAt" => DateTime.to_iso8601(@now)})
      end
    end

    assert {:error, :receipt_unavailable} = Archiver.sweep(tracker, "write", @now, request)
    assert_received :independent_archive
    assert File.read!(path) == "existing"
  end

  @tag :tmp_dir
  test "exact Done uses the current continuous interval, records manual time before archiving and rechecks", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    tracker = Map.merge(@tracker, %{archive_done_state_id: "s", time_dir: dir})

    good =
      Map.merge(issue("manual"), %{
        "identifier" => "EX-1",
        "startedAt" => nil,
        "stateHistory" => %{
          "nodes" => [%{"stateId" => "s", "startedAt" => @cutoff, "endedAt" => nil}]
        }
      })

    reopened = put_in(good, ["stateHistory", "nodes", Access.at(0), "startedAt"], "2026-11-30T12:00:00.001Z")

    request = fn q, vars, _ ->
      cond do
        q =~ "ArchiveCandidates" ->
          page(["manual"], nil)

        q =~ "ArchiveCheck" ->
          assert q =~ "stateHistory(last: 1)"
          [value | rest] = Process.get(:reads, [good])
          Process.put(:reads, rest)
          {:ok, %{"data" => %{"issue" => value}}}

        q =~ "ArchiveTerminal" ->
          assert q =~ "trash: false"
          [file] = Path.wildcard(Path.join(dir, "intervals/*.json"))
          assert %{"id" => "manual", "doneSince" => @cutoff, "startedAt" => nil} = file |> File.read!() |> Jason.decode!()
          send(self(), :manual_archive)
          archive_reply(%{"id" => vars.id, "archivedAt" => DateTime.to_iso8601(@now)})
      end
    end

    for reads <- [[reopened], [put_in(good, ["state", "id"], "different")], [Map.delete(good, "stateHistory")], [good, reopened]] do
      Process.put(:reads, reads)
      assert :ok = Archiver.sweep(tracker, "write", @now, request)
      refute_received :manual_archive
      assert %{"status" => "checked", "candidate_count" => 1, "archived_count" => 0} = dir |> Path.join(".archive-poll") |> File.read!() |> Jason.decode!()
    end

    Process.put(:reads, [good, good])
    assert :ok = Archiver.sweep(tracker, "write", @now, request)
    assert_received :manual_archive
    assert %{"status" => "checked", "candidate_count" => 1, "archived_count" => 1} = dir |> Path.join(".archive-poll") |> File.read!() |> Jason.decode!()
    [file] = Path.wildcard(Path.join(dir, "intervals/*.json"))
    File.write!(file, "unexpected")

    for invalid <- [nil, file, dir] do
      Process.put(:reads, [good])
      assert {:error, :receipt_unavailable} = Archiver.sweep(%{tracker | time_dir: invalid}, "write", @now, request)
      refute_received :manual_archive
    end
  end

  defp archive_reply(entity), do: {:ok, %{"data" => %{"issueArchive" => %{"success" => true, "entity" => entity}}}}

  defp issue(id, type \\ "completed") do
    %{
      "id" => id,
      "project" => %{"slugId" => "example"},
      "archivedAt" => nil,
      "completedAt" => @cutoff,
      "canceledAt" => @cutoff,
      "state" => %{"id" => "s", "type" => type},
      "children" => %{"nodes" => []},
      "history" => %{"nodes" => [%{"fromStateId" => "p", "toStateId" => "s", "createdAt" => @cutoff}], "pageInfo" => %{"hasNextPage" => false}}
    }
  end

  defp page(ids, cursor) do
    {:ok,
     %{
       "data" => %{
         "issues" => %{
           "nodes" => Enum.map(ids, &%{"id" => &1}),
           "pageInfo" => %{"hasNextPage" => cursor != nil, "endCursor" => cursor}
         }
       }
     }}
  end
end
