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
