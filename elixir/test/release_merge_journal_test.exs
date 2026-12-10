defmodule SymphonyElixir.ReleaseMergeJournalTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.ReleaseMergeJournal, as: Journal

  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @commit String.duplicate("d", 40)
  @candidate %{repository: "Example/Project", target: "release/v1.2", number: 19, base: @base, head: @head, tree: @tree}
  @evidence @candidate
            |> Map.drop([:base])
            |> Map.merge(%{merged: true, merge_commit: @commit, parents: [@base]})

  @tag :tmp_dir
  test "exactly one concurrent request claims and subsequent paths are read-only", %{tmp_dir: dir} do
    server = start_supervised!({Journal, Path.join(dir, "merge.dets")})
    assert {:ok, :unclaimed} = Journal.lookup(server, @candidate)

    results =
      List.duplicate(@candidate, 12)
      |> Task.async_stream(&Journal.claim(server, &1))
      |> Enum.frequencies()

    assert results == %{{:ok, {:ok, :dispatch}} => 1, {:ok, {:ok, :reconcile}} => 11}
    assert {:ok, :uncertain} = Journal.lookup(server, @candidate)
    assert {:ok, :reconcile} = Journal.claim(server, %{@candidate | repository: "example/project"})

    for changed <- [
          %{@candidate | target: "main"},
          %{@candidate | head: @commit},
          %{@candidate | base: @commit},
          %{@candidate | tree: @commit}
        ] do
      assert {:error, :merge_attempt_conflict} = Journal.claim(server, changed)
      assert {:error, :merge_attempt_conflict} = Journal.lookup(server, changed)
    end

    assert {:ok, :dispatch} = Journal.claim(server, %{@candidate | number: 20})
    assert {:ok, :dispatch} = Journal.claim(server, %{@candidate | repository: "example/other"})
  end

  @tag :tmp_dir
  test "remembers ambiguous and successful attempts after restart", %{tmp_dir: dir} do
    path = Path.join(dir, "merge.dets")
    assert {:ok, first} = Journal.start_link(path)
    assert {:ok, :dispatch} = Journal.claim(first, @candidate)
    :ok = GenServer.stop(first)

    assert {:ok, replay} = Journal.start_link(path)
    assert {:ok, :uncertain} = Journal.lookup(replay, @candidate)
    assert {:ok, :reconcile} = Journal.claim(replay, @candidate)
    assert {:ok, @commit} = Journal.confirm(replay, @candidate, @evidence)
    :ok = GenServer.stop(replay)

    server = start_supervised!({Journal, path})
    assert {:ok, {:confirmed, @commit}} = Journal.lookup(server, @candidate)
    assert {:ok, :reconcile} = Journal.claim(server, @candidate)
    assert {:ok, @commit} = Journal.confirm(server, @candidate, @evidence)
    assert {:error, :merge_evidence_conflict} = Journal.confirm(server, @candidate, %{@evidence | merge_commit: @head})
  end

  @tag :tmp_dir
  test "recovery requests are distinct from merge claims and validate exact evidence", %{tmp_dir: dir} do
    server = start_supervised!({Journal, Path.join(dir, "merge.dets")})
    evidence = %{run_id: 1234, attempt: 2}
    assert {:error, :invalid_recovery_evidence} = Journal.record_recovery(server, @candidate, %{evidence | run_id: 0})
    assert {:error, :recovery_not_found} = Journal.acknowledge_recovery(server, @candidate, evidence)
    assert {:ok, id, :pending} = Journal.record_recovery(server, @candidate, evidence)
    assert {:ok, ^id, :pending} = Journal.record_recovery(server, @candidate, evidence)
    assert {:error, :recovery_not_dispatched} = Journal.acknowledge_recovery(server, @candidate, evidence)
    assert {:ok, ^id, :dispatch} = Journal.reserve_recovery(server, @candidate, evidence, 0)
    assert {:ok, ^id, :handed_off} = Journal.acknowledge_recovery(server, @candidate, evidence)
    assert {:ok, ^id, :handed_off} = Journal.acknowledge_recovery(server, @candidate, evidence)
    assert {:ok, other, :pending} = Journal.record_recovery(server, @candidate, %{evidence | attempt: 3})
    refute id == other
    assert {:ok, :unclaimed} = Journal.lookup(server, @candidate)
    assert {:ok, :dispatch} = Journal.claim(server, @candidate)
    assert {:error, :merge_claim_not_clear} = Journal.record_recovery(server, @candidate, %{evidence | attempt: 4})
    assert {:ok, ^id, :handed_off} = Journal.lookup_recovery(server, @candidate, evidence)
  end

  @tag :tmp_dir
  test "handoff cooldown and three-attempt total survive journal restart", %{tmp_dir: dir} do
    path = Path.join(dir, "merge.dets")
    assert {:ok, first} = Journal.start_link(path)
    evidence = %{run_id: 1234, attempt: 2}
    assert {:ok, id, :pending} = Journal.record_recovery(first, @candidate, evidence)
    assert {:ok, ^id, :dispatch} = Journal.reserve_recovery(first, @candidate, evidence, 5000)
    assert {:ok, ^id, :backoff} = Journal.reserve_recovery(first, @candidate, evidence, 19_999)
    :ok = GenServer.stop(first)

    assert {:ok, replay} = Journal.start_link(path)
    assert {:ok, ^id, :backoff} = Journal.reserve_recovery(replay, @candidate, evidence, 19_999)
    assert {:ok, ^id, :dispatch} = Journal.reserve_recovery(replay, @candidate, evidence, 20_000)
    assert {:ok, ^id, :backoff} = Journal.reserve_recovery(replay, @candidate, evidence, 79_999)
    assert {:ok, ^id, :dispatch} = Journal.reserve_recovery(replay, @candidate, evidence, 80_000)
    :ok = GenServer.stop(replay)

    server = start_supervised!({Journal, path})
    assert {:ok, ^id, :exhausted} = Journal.reserve_recovery(server, @candidate, evidence, 900_000)
    assert {:ok, ^id, :handed_off} = Journal.acknowledge_recovery(server, @candidate, evidence)
    assert {:ok, ^id, :handed_off} = Journal.reserve_recovery(server, @candidate, evidence, 900_001)
  end

  @tag :tmp_dir
  test "confirmation refuses unclaimed, wrong-snapshot and unverified evidence", %{tmp_dir: dir} do
    server = start_supervised!({Journal, Path.join(dir, "merge.dets")})
    assert {:error, :merge_attempt_not_found} = Journal.confirm(server, @candidate, @evidence)
    assert {:ok, :dispatch} = Journal.claim(server, @candidate)

    for rejected <- [
          %{@evidence | repository: "example/other"},
          %{@evidence | number: 20},
          %{@evidence | target: "main"},
          %{@evidence | head: @commit},
          %{@evidence | tree: @commit},
          %{@evidence | parents: [@head]},
          %{@evidence | parents: [@base, @head]},
          %{@evidence | merged: false},
          %{@evidence | merge_commit: @base},
          %{@evidence | merge_commit: "main"}
        ] do
      assert {:error, :invalid_merge_evidence} = Journal.confirm(server, @candidate, rejected)
    end

    changed = %{@candidate | tree: @commit}
    assert {:error, :merge_attempt_conflict} = Journal.confirm(server, changed, %{@evidence | tree: @commit})
    assert {:ok, :uncertain} = Journal.lookup(server, @candidate)
  end

  @tag :tmp_dir
  test "normal merge commits bind their two ordered parents without allowing a cross-mode replay", %{tmp_dir: dir} do
    server = start_supervised!({Journal, Path.join(dir, "merge.dets")})
    candidate = Map.put(@candidate, :mode, :merge)
    assert {:ok, :dispatch} = Journal.claim(server, candidate)
    assert {:error, :merge_attempt_conflict} = Journal.claim(server, @candidate)
    assert {:error, :invalid_merge_evidence} = Journal.confirm(server, candidate, @evidence)
    switched = %{@evidence | parents: [@head, @base]}
    assert {:error, :invalid_merge_evidence} = Journal.confirm(server, candidate, switched)
    assert {:ok, @commit} = Journal.confirm(server, candidate, %{@evidence | parents: [@base, @head]})
    assert {:ok, {:confirmed, @commit}} = Journal.lookup(server, candidate)
    assert {:error, :merge_attempt_conflict} = Journal.lookup(server, @candidate)
  end

  @tag :tmp_dir
  test "malformed journal state and write errors never grant a claim", %{tmp_dir: dir} do
    path = Path.join(dir, "merge.dets")
    server = start_supervised!({Journal, path})
    slot = {"example/project", 19}
    normalized = Map.merge(@candidate, %{repository: "example/project", mode: :squash})

    assert :ok = :dets.insert(Journal, {slot, {1, normalized, {:confirmed, "not a hash"}}})
    assert {:error, :merge_journal_unavailable} = Journal.lookup(server, @candidate)
    assert :ok = :dets.insert(Journal, {slot, :invalid})
    assert {:error, :merge_journal_unavailable} = Journal.claim(server, @candidate)
    assert :ok = :dets.delete(Journal, slot)
    evidence = %{run_id: 1234, attempt: 1}
    recovery = {:recovery, normalized, 1234, 1}
    assert :ok = :dets.insert(Journal, {recovery, :invalid})
    assert {:error, :merge_journal_unavailable} = Journal.record_recovery(server, @candidate, evidence)
    assert :ok = :dets.delete(Journal, recovery)

    assert Journal ==
             :sys.replace_state(server, fn table ->
               :ok = :dets.close(table)
               {:ok, ^table} = :dets.open_file(table, file: String.to_charlist(path), access: :read)
               table
             end)

    assert {:error, :merge_journal_unavailable} = Journal.claim(server, @candidate)
    assert {:error, :merge_journal_unavailable} = Journal.record_recovery(server, @candidate, evidence)
  end

  @tag :tmp_dir
  test "invalid options and input cannot be written", %{tmp_dir: dir} do
    assert {:stop, :merge_journal_unavailable} = Journal.init("relative")
    invalid_file = Path.join(dir, "not-a-journal")
    File.write!(invalid_file, "invalid dataset")
    assert {:stop, :merge_journal_unavailable} = Journal.init(invalid_file)
    server = start_supervised!({Journal, Path.join(dir, "merge.dets")})

    for invalid <- [
          nil,
          %{@candidate | repository: ""},
          %{@candidate | target: "@{-1}"},
          %{@candidate | base: @head},
          Map.put(@candidate, :mode, :rebase)
        ] do
      assert {:error, :invalid_merge_attempt} = Journal.claim(server, invalid)
      assert {:error, :invalid_merge_attempt} = Journal.lookup(server, invalid)
    end

    assert {:ok, :unclaimed} = Journal.lookup(server, @candidate)
  end
end
