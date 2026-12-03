defmodule SymphonyElixir.LinearArchiverTest do
  use ExUnit.Case, async: true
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
