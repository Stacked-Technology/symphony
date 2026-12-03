defmodule SymphonyElixir.BatchCandidateTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.BatchCandidate

  @identity %{name: "Symphony", email: "symphony@users.noreply.github.com", timestamp: 1_800_000_000}
  @tag :tmp_dir
  test "preserves attributed changeset ancestry and writes only objects", %{tmp_dir: directory} do
    base = init(directory)
    change_a = change(directory, "one", base, "one.txt", "one")
    change_b = change(directory, "two", base, "two.txt", "two")
    git(directory, ["switch", "main"])
    before = snapshot(directory)

    assert {:ok, %{base: ^base, changesets: [^change_a, ^change_b], head: head, tree: tree} = candidate} =
             BatchCandidate.prepare(directory, base, [change_a, change_b], @identity)

    assert git(directory, ["rev-parse", "#{head}^{tree}"]) == tree
    assert git(directory, ["show", "#{head}:one.txt"]) == "one"
    assert git(directory, ["show", "#{head}:two.txt"]) == "two"
    assert git(directory, ["merge-base", head, change_a]) == change_a
    assert git(directory, ["merge-base", head, change_b]) == change_b
    assert git(directory, ["rev-parse", "#{head}^1^1"]) == base
    assert git(directory, ["show", "-s", "--format=%an", change_a]) == "Author one"
    assert git(directory, ["show", "-s", "--format=%an", change_b]) == "Author two"
    assert BatchCandidate.prepare(directory, base, [change_a, change_b], @identity) == {:ok, candidate}
    assert snapshot(directory) == before
  end

  @tag :tmp_dir
  test "a conflict does not advance any refs or return a candidate", %{tmp_dir: directory} do
    base = init(directory)
    change_a = change(directory, "one", base, "shared.txt", "one")
    change_b = change(directory, "two", base, "shared.txt", "two")
    before = snapshot(directory)
    assert {:error, {:conflict, ^change_b}} = BatchCandidate.prepare(directory, base, [change_a, change_b], @identity)
    assert snapshot(directory) == before
  end

  @tag :tmp_dir
  test "rejects absent, non-commit, same and unbased objects before integration", %{tmp_dir: directory} do
    base = init(directory)
    change_a = change(directory, "one", base, "one.txt", "one")
    change_b = change(directory, "two", base, "two.txt", "two")
    blob = git(directory, ["rev-parse", "#{base}:shared.txt"])
    missing = String.duplicate("e", 40)

    for {request_base, changesets} <- [
          {base, [base]},
          {base, [missing]},
          {missing, [change_a]},
          {blob, [change_a]},
          {base, [blob]},
          {change_a, [change_b]}
        ] do
      assert {:error, :missing_or_unbased_changeset} =
               BatchCandidate.prepare(directory, request_base, changesets, @identity)
    end

    assert {:error, :git_unavailable} =
             BatchCandidate.prepare(directory, base, [change_a], %{@identity | timestamp: 100_000_000_000_000_000_000})
  end

  @tag :tmp_dir
  test "does not return a candidate when a required tree object is missing", %{tmp_dir: directory} do
    base = init(directory)
    change = change(directory, "one", base, "one.txt", "one")
    <<prefix::binary-size(2), suffix::binary>> = git(directory, ["rev-parse", "#{change}^{tree}"])
    File.rm!(Path.join([directory, ".git", "objects", prefix, suffix]))
    assert {:error, :git_unavailable} = BatchCandidate.prepare(directory, base, [change], @identity)
  end

  @tag :tmp_dir
  test "rejects repositories with custom executable merge drivers", %{tmp_dir: directory} do
    base = init(directory)
    change = change(directory, "one", base, "one.txt", "one")
    git(directory, ["config", "merge.custom.driver", "false"])
    assert {:error, :git_unavailable} = BatchCandidate.prepare(directory, base, [change], @identity)
  end

  @tag :tmp_dir
  test "fails closed when Git is missing", %{tmp_dir: directory} do
    base = String.duplicate("a", 40)
    change = String.duplicate("b", 40)
    path = System.fetch_env!("PATH")
    System.put_env("PATH", directory)

    try do
      assert {:error, :git_unavailable} = BatchCandidate.prepare(directory, base, [change], @identity)
    after
      System.put_env("PATH", path)
    end
  end

  test "rejects ambiguous IDs and invalid identities" do
    base = String.duplicate("a", 40)
    change = String.duplicate("b", 40)

    for {dir, request_base, changesets, identity} <- [
          {"relative", base, [change], @identity},
          {"/tmp", "main", [change], @identity},
          {"/tmp", base, ["main"], @identity},
          {"/tmp", base, [], @identity},
          {"/tmp", base, [change, change], @identity},
          {"/tmp", base, [change | :invalid], @identity},
          {"/tmp", base, [change], nil},
          {"/tmp", base, [change], %{@identity | email: "invalid"}},
          {"/tmp", base, [change], %{@identity | name: "no\nnewline"}},
          {"/tmp", base, [change], %{@identity | timestamp: -1}}
        ] do
      assert {:error, :invalid_candidate_request} = BatchCandidate.prepare(dir, request_base, changesets, identity)
    end
  end

  @tag :tmp_dir
  test "rebuilds stale exact batches as independently usable, attributed commits", %{tmp_dir: dir} do
    base = init(dir)
    a = change(dir, "one", base, "one.txt", "one")
    b = change(dir, "two", base, "two.txt", "two")
    target = change(dir, "advanced", base, "target.txt", "new")
    {:ok, original} = BatchCandidate.prepare(dir, base, [a, b], @identity)
    before = snapshot(dir)

    assert {:ok,
            %{
              candidate: %{base: ^target, head: head, changesets: [replacement_a, replacement_b]} = rebuilt,
              rebased: [%{original: ^a, commit: replacement_a}, %{original: ^b, commit: replacement_b}],
              conflicts: [],
              blocked: [],
              interactions: [],
              unchanged: [],
              already_integrated: []
            } = outcome} = BatchCandidate.rebase(dir, original, target, @identity)

    assert rebuilt == elem(BatchCandidate.prepare(dir, target, [replacement_a, replacement_b], @identity), 1)
    assert git(dir, ["rev-parse", replacement_a <> "^1", replacement_a <> "^2"]) == "#{target}
#{a}"
    assert git(dir, ["rev-parse", replacement_b <> "^1", replacement_b <> "^2"]) == "#{target}
#{b}"
    assert git(dir, ["show", "-s", "--format=%an", replacement_a <> "^2"]) == "Author one"
    assert git(dir, ["show", "-s", "--format=%an", replacement_b <> "^2"]) == "Author two"
    assert git(dir, ["ls-tree", "--name-only", replacement_a]) == "one.txt
shared.txt
target.txt"
    assert git(dir, ["ls-tree", "--name-only", replacement_b]) == "shared.txt
target.txt
two.txt"
    assert git(dir, ["show", head <> ":target.txt"]) == "new"
    assert rebuilt.tree != original.tree and rebuilt.head != original.head
    assert BatchCandidate.rebase(dir, original, target, @identity) == {:ok, outcome}
    assert snapshot(dir) == before
  end

  @tag :tmp_dir
  test "reports an exact direct conflict without stopping independent replacements", %{tmp_dir: dir} do
    base = init(dir)
    a = change(dir, "one", base, "shared.txt", "conflicts")
    b = change(dir, "two", base, "two.txt", "retained")
    target = change(dir, "advanced", base, "shared.txt", "target")
    {:ok, original} = BatchCandidate.prepare(dir, base, [a, b], @identity)
    before = snapshot(dir)

    assert {:ok, outcome} = BatchCandidate.rebase(dir, original, target, @identity)
    assert %{conflicts: [^a], rebased: [%{original: ^b, commit: replacement}], candidate: candidate} = outcome
    assert outcome.interactions == []

    assert git(dir, ["show", candidate.head <> ":shared.txt"]) == "target"
    assert git(dir, ["show", candidate.head <> ":two.txt"]) == "retained"
    assert {:ok, ^candidate} = BatchCandidate.prepare(dir, target, [replacement], @identity)
    assert snapshot(dir) == before
  end

  @tag :tmp_dir
  test "keeps direct failures separate from an interaction introduced by a Git directory rename", %{tmp_dir: dir} do
    init(dir)
    File.mkdir!(Path.join(dir, "a"))
    File.mkdir!(Path.join(dir, "b"))
    File.write!(Path.join(dir, "a/from_a"), "first")
    File.write!(Path.join(dir, "b/from_b"), "second")
    git(dir, ["add", "."])
    git(dir, ["commit", "-m", "Directories"])
    base = git(dir, ["rev-parse", "HEAD"])
    git(dir, ["config", "merge.directoryRenames", "true"])
    a = change(dir, "one", base, "a/new", "one")
    b = change(dir, "two", base, "b/new", "two")
    c = change(dir, "three", base, "kept.txt", "three")
    assert {:ok, original} = BatchCandidate.prepare(dir, base, [a, b, c], @identity)
    git(dir, ["switch", "-c", "target", base])
    git(dir, ["mv", "a/from_a", "b/from_a"])
    git(dir, ["commit", "-m", "Move a into b"])
    target = git(dir, ["rev-parse", "HEAD"])
    before = snapshot(dir)

    assert {:ok,
            %{
              conflicts: [],
              interactions: [%{original: ^b, with: [^a]}],
              rebased: [%{original: ^a}, %{original: ^c}],
              candidate: rebuilt
            }} = BatchCandidate.rebase(dir, original, target, @identity)

    assert git(dir, ["show", rebuilt.head <> ":b/new"]) == "one"
    assert git(dir, ["show", rebuilt.head <> ":kept.txt"]) == "three"
    assert snapshot(dir) == before
  end

  @tag :tmp_dir
  test "does not repeat reachable original work or misreport equal trees as new delivery", %{tmp_dir: dir} do
    base = init(dir)
    a = change(dir, "one", base, "one.txt", "already in ancestry")
    b = change(dir, "two", base, "two.txt", "equivalent delta")
    target = change(dir, "advanced", a, "two.txt", "equivalent delta")
    {:ok, original} = BatchCandidate.prepare(dir, base, [a, b], @identity)

    assert {:ok, %{already_integrated: [^a], unchanged: [^b], rebased: [], candidate: nil, conflicts: []}} =
             BatchCandidate.rebase(dir, original, target, @identity)
  end

  @tag :tmp_dir
  test "blocks pending Git dependencies instead of claiming an independent worker replay", %{tmp_dir: dir} do
    base = init(dir)
    a = change(dir, "one", base, "one.txt", "prerequisite")
    b = change(dir, "two", a, "two.txt", "dependent")
    c = change(dir, "three", base, "three.txt", "independent")
    target = change(dir, "advanced", base, "target.txt", "new")
    {:ok, original} = BatchCandidate.prepare(dir, base, [a, b, c], @identity)

    assert {:ok, outcome} = BatchCandidate.rebase(dir, original, target, @identity)
    assert %{blocked: [%{original: ^b, prerequisites: [^a]}], rebased: [%{original: ^a}, %{original: ^c}]} = outcome

    target_with_a = change(dir, "next", a, "target.txt", "new")

    assert {:ok, %{already_integrated: [^a], blocked: [], rebased: [%{original: ^b}, %{original: ^c}]}} =
             BatchCandidate.rebase(dir, original, target_with_a, @identity)
  end

  @tag :tmp_dir
  test "rejects unverifiable old lineage, rewritten targets and invalid exact inputs", %{tmp_dir: dir} do
    root = init(dir)
    base = change(dir, "original-base", root, "base.txt", "based")
    a = change(dir, "one", base, "one.txt", "one")
    b = change(dir, "two", base, "two.txt", "two")
    target = change(dir, "advanced", base, "target.txt", "valid")
    redirected = change(dir, "divergent", root, "other.txt", "invalid")
    {:ok, original} = BatchCandidate.prepare(dir, base, [a, b], @identity)

    for bad <- [
          %{original | base: String.duplicate("e", 40)},
          %{original | tree: String.duplicate("e", 40)},
          %{original | changesets: [b, a]},
          %{original | changesets: [b]},
          %{original | changesets: [redirected]},
          %{original | head: b}
        ] do
      assert {:error, :unverified_original_candidate} = BatchCandidate.rebase(dir, bad, target, @identity)
    end

    for invalid <- [nil, %{original | changesets: []}, %{original | changesets: [a | :improper]}] do
      assert {:error, :invalid_candidate_request} = BatchCandidate.rebase(dir, invalid, target, @identity)
    end

    assert {:error, :invalid_candidate_request} = BatchCandidate.rebase(dir, original, base, @identity)
    assert {:error, :invalid_candidate_request} = BatchCandidate.rebase(dir, original, "main", @identity)
    assert {:error, :unverified_new_base} = BatchCandidate.rebase(dir, original, String.duplicate("f", 40), @identity)
    assert {:error, :target_not_descendant} = BatchCandidate.rebase(dir, original, redirected, @identity)
    git(dir, ["config", "merge.custom.driver", "false"])
    assert {:error, :git_unavailable} = BatchCandidate.rebase(dir, original, target, @identity)
  end

  @tag :tmp_dir
  test "unavailable Git proofs and writes hold rather than asserting a task conflict", %{tmp_dir: dir} do
    base = init(dir)
    original_commit = change(dir, "one", base, "one.txt", "one")
    target = change(dir, "target", base, "target.txt", "new")
    assert {:ok, original} = BatchCandidate.prepare(dir, base, [original_commit], @identity)
    assert {:ok, %{rebased: [%{commit: replacement}]}} = BatchCandidate.rebase(dir, original, target, @identity)
    before = snapshot(dir)

    for failed_command <- [
          "merge-base --is-ancestor #{base} #{target}",
          "merge-base --is-ancestor #{original_commit} #{target}",
          "rev-list --max-count=4097 #{original_commit} ^#{target}",
          "merge-tree --write-tree #{target} #{original_commit}",
          "merge-tree --write-tree #{target} #{replacement}"
        ] do
      with_git_failure(dir, failed_command, fn ->
        assert {:error, :git_unavailable} = BatchCandidate.rebase(dir, original, target, @identity)
      end)
    end

    assert snapshot(dir) == before
  end

  defp with_git_failure(dir, command, test) do
    git = System.find_executable("git")
    path = System.fetch_env!("PATH")
    bin = Path.join(Path.dirname(dir), Path.basename(dir) <> "-git-fault")
    File.mkdir_p!(bin)
    wrapper = Path.join(bin, "git")

    File.write!(wrapper, """
    #!/bin/sh
    case "$*" in
      *"#{command}"*) exit 128 ;;
    esac
    exec "#{git}" "$@"
    """)

    File.chmod!(wrapper, 0o700)
    System.put_env("PATH", bin <> ":" <> path)

    try do
      test.()
    after
      System.put_env("PATH", path)
      File.rm_rf!(bin)
    end
  end

  defp init(directory) do
    git(directory, ["init", "-b", "main"])
    git(directory, ["config", "user.name", "Base Author"])
    git(directory, ["config", "user.email", "base@example.invalid"])
    File.write!(Path.join(directory, "shared.txt"), "base")
    git(directory, ["add", "."])
    git(directory, ["commit", "-m", "Base"])
    git(directory, ["rev-parse", "HEAD"])
  end

  defp change(directory, branch, base, file, content) do
    git(directory, ["switch", "-c", branch, base])
    File.write!(Path.join(directory, file), content)
    git(directory, ["add", file])
    git(directory, ["commit", "--author=Author #{branch} <#{branch}@example.invalid>", "-m", "Change #{branch}"])
    git(directory, ["rev-parse", "HEAD"])
  end

  defp snapshot(directory) do
    {
      git(directory, ["show-ref"]),
      git(directory, ["rev-parse", "HEAD"]),
      File.read!(Path.join(directory, ".git/index")),
      git(directory, ["status", "--porcelain"])
    }
  end

  defp git(directory, args) do
    {output, 0} =
      System.cmd("git", ["-C", directory | args],
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}],
        stderr_to_stdout: true
      )

    String.trim(output)
  end
end
