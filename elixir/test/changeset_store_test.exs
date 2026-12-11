defmodule SymphonyElixir.ChangesetStoreTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.ChangesetStore

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-changesets-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))
    worker = Path.join(root, "worker")
    durable = Path.join(root, "durable.git")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    git(root, ["init", "--object-format=sha1", "-b", "main", worker])
    git(root, ["init", "--object-format=sha1", "--bare", durable])
    original = commit(worker, "original", "Base")
    base = commit(worker, "base", "Base")
    alice = commit(worker, "alice", "Alice")
    git(worker, ["switch", "--detach", base])
    bob = commit(worker, "bob", "Bob")
    git(worker, ["switch", "-c", "batch", alice])
    git(worker, ["merge", "--no-ff", "-m", "Combine changesets", bob])
    head = git(worker, ["rev-parse", "HEAD"])
    tree = git(worker, ["rev-parse", "HEAD^{tree}"])

    git(durable, ["fetch", "--no-tags", "--no-write-fetch-head", "--", worker, "batch:refs/import/batch"])
    assert {:ok, store} = ChangesetStore.open(durable, "fixture/delivery")

    %{
      store: store,
      worker: worker,
      durable: durable,
      original: original,
      alice: %{target: "refs/heads/main", head: alice, base: base, worker: "DEMO-1/attempt-1"},
      bob: %{target: "refs/heads/main", head: bob, base: base, worker: "DEMO-2/attempt-1"},
      candidate: %{target: "refs/heads/main", head: head, base: base},
      tree: tree
    }
  end

  test "only matching, complete SHA-1 commit bytes prove a local tree", ctx do
    %{head: head} = ctx.candidate
    assert {:ok, ctx.tree} == ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", head)
    assert :unknown == ChangesetStore.verified_commit_tree(ctx.store, "fixture/other", head)
    assert :unknown == ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", "main")
    assert :unknown == ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", String.duplicate("z", 40))
    assert :unknown == ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", String.duplicate("0", 40))

    git(ctx.durable, ["replace", head, ctx.original])
    assert {:ok, ctx.tree} == ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", head)

    substitute = "exec \"$real\" --git-dir \"#{ctx.durable}\" --no-replace-objects cat-file commit #{ctx.original}"

    with_git_interceptor(ctx, "if [ \"$arg\" = cat-file ]; then #{substitute}; fi", fn ->
      assert :unknown == ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", head)
    end)
  end

  test "local proof falls back for bounded reads and Git startup failure", ctx do
    prove = fn -> ChangesetStore.verified_commit_tree(ctx.store, "fixture/delivery", ctx.candidate.head) end

    for command <- ["printf 'not a commit\\n'; exit 0", "exec /bin/sleep 4", "exec /usr/bin/head -c 70000 /dev/zero"] do
      with_git_interceptor(ctx, "if [ \"$arg\" = cat-file ]; then #{command}; fi", fn ->
        assert :unknown == prove.()
      end)
    end

    bad_store = %{ctx.store | git_dir: {:invalid, :path}}
    assert :unknown == ChangesetStore.verified_commit_tree(bad_store, "fixture/delivery", ctx.candidate.head)
  end

  test "intake is idempotent and its key binds every identity field", ctx do
    %{store: store, alice: alice, bob: bob} = ctx
    assert {:ok, key} = ChangesetStore.intake(store, alice)
    assert {:ok, ^key} = ChangesetStore.intake(store, alice)
    assert {:ok, %{changesets: changesets, candidates: candidates}} = ChangesetStore.recover(store)
    assert %{^key => saved} = changesets
    assert map_size(changesets) == 1
    assert candidates == %{}
    assert saved == Map.merge(alice, %{repository: "fixture/delivery", key: key})

    variants = [
      %{alice | head: bob.head},
      %{alice | base: ctx.original},
      %{alice | target: "refs/heads/next"},
      %{alice | worker: "DEMO-1/attempt-2"}
    ]

    keys =
      Enum.map(variants, fn submission ->
        assert {:ok, variant_key} = ChangesetStore.intake(store, submission)
        variant_key
      end)

    assert Enum.uniq([key | keys]) == [key | keys]
    assert {:ok, other} = ChangesetStore.open(ctx.durable, "fixture/other")
    assert {:error, :not_found} = ChangesetStore.fetch_changeset(other, key)
    assert {:ok, other_key} = ChangesetStore.intake(other, alice)
    refute other_key in [key | keys]
    assert {:ok, %{changesets: %{^other_key => _}}} = ChangesetStore.recover(other)
  end

  test "recovery retains the candidate, held uncertainty, and original Git objects after cleanup", ctx do
    %{durable: durable, store: store} = ctx
    {input, alice_key, bob_key} = record_members(ctx)
    assert {:ok, key} = ChangesetStore.put_candidate(store, input)
    assert {:ok, %{status: :recorded} = candidate} = ChangesetStore.fetch_candidate(store, key)
    assert candidate == Map.merge(input, %{key: key, repository: "fixture/delivery", tree: ctx.tree, status: :recorded})
    assert :ok = ChangesetStore.hold_candidate(store, key, "validation outcome unknown")

    File.rm_rf!(ctx.worker)
    git(durable, ["update-ref", "-d", "refs/import/batch"])
    git(durable, ["gc", "--prune=now"])

    assert {:ok, reopened} = ChangesetStore.open(durable, "fixture/delivery")
    assert {:ok, restored} = ChangesetStore.recover(reopened)
    assert %{changesets: %{^alice_key => alice, ^bob_key => bob}, candidates: %{^key => held}} = restored
    assert held == %{candidate | status: {:held, "validation outcome unknown"}}
    assert alice.head == ctx.alice.head
    assert bob.head == ctx.bob.head
    assert git(durable, ["show", "-s", "--format=%an <%ae>", alice.head]) == "Alice <fixture@example.invalid>"
    assert git(durable, ["show", "-s", "--format=%an <%ae>", bob.head]) == "Bob <fixture@example.invalid>"
    assert git(durable, ["rev-parse", candidate.head <> "^{tree}"]) == candidate.tree
    assert git(durable, ["show", "-s", "--format=%P", candidate.head]) == "#{alice.head} #{bob.head}"
    assert {:ok, ^alice_key} = ChangesetStore.intake(reopened, ctx.alice)
    assert {:ok, ^key} = ChangesetStore.put_candidate(reopened, input)
    assert :ok = ChangesetStore.hold_candidate(reopened, key, "validation outcome unknown")
    assert {:error, :already_held} = ChangesetStore.hold_candidate(reopened, key, "other uncertainty")
    reordered = %{input | changesets: [bob_key, alice_key]}
    assert {:error, :record_conflict} = ChangesetStore.put_candidate(reopened, reordered)
    assert {:ok, ^held} = ChangesetStore.fetch_candidate(reopened, key)
  end

  test "invalid and unrecorded members cannot be given candidate attribution", ctx do
    %{store: store} = ctx
    {input, alice_key, bob_key} = record_members(ctx)
    unknown = String.duplicate("0", 64)
    assert {:error, :invalid_changeset} = ChangesetStore.intake(store, nil)
    assert {:error, :invalid_candidate} = ChangesetStore.put_candidate(store, nil)
    assert {:error, :invalid_changeset} = ChangesetStore.intake(store, %{ctx.alice | head: "main"})
    assert {:error, :invalid_changeset} = ChangesetStore.intake(store, %{ctx.alice | worker: " "})
    assert {:error, :unknown_commit} = ChangesetStore.intake(store, %{ctx.alice | base: String.duplicate("1", 40)})
    assert {:error, :not_an_ancestor} = ChangesetStore.intake(store, %{ctx.alice | base: ctx.bob.head})

    assert {:error, :unknown_changeset} = ChangesetStore.put_candidate(store, %{input | changesets: [unknown]})
    duplicate = %{input | changesets: [alice_key, alice_key]}
    improper = %{input | changesets: [alice_key | bob_key]}
    assert {:error, :invalid_candidate} = ChangesetStore.put_candidate(store, duplicate)
    assert {:error, :invalid_candidate} = ChangesetStore.put_candidate(store, %{input | changesets: []})
    assert {:error, :invalid_candidate} = ChangesetStore.put_candidate(store, improper)
    assert {:error, :changeset_scope_mismatch} = ChangesetStore.put_candidate(store, %{input | base: ctx.original})
    assert {:error, :changeset_scope_mismatch} = ChangesetStore.put_candidate(store, %{input | target: "refs/heads/other"})
    assert {:error, :not_an_ancestor} = ChangesetStore.put_candidate(store, %{input | head: ctx.alice.head})

    assert {:ok, other} = ChangesetStore.open(ctx.durable, "fixture/other")
    assert {:error, :unknown_changeset} = ChangesetStore.put_candidate(other, input)
    assert {:error, :not_found} = ChangesetStore.hold_candidate(store, unknown, "unknown")
    assert {:error, :invalid_hold} = ChangesetStore.hold_candidate(store, unknown, " ")
    assert {:error, :invalid_key} = ChangesetStore.fetch_candidate(store, "../main")
    assert {:ok, %{candidates: candidates}} = ChangesetStore.recover(store)
    assert candidates == %{}
  end

  test "a ref update interrupted before publication leaves the last committed state recoverable", ctx do
    %{store: store, durable: durable} = ctx
    {input, _, _} = record_members(ctx)
    assert {:ok, key} = ChangesetStore.put_candidate(store, input)
    ref = record_ref(durable, :candidates, key)
    initial_oid = git(durable, ["rev-parse", ref])
    lock = Path.join(durable, ref <> ".lock")

    git(durable, ["update-ref", "-d", ref])
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, initial_oid <> "\n", [:exclusive])
    assert {:error, {:git_failed, _}} = ChangesetStore.put_candidate(store, input)
    assert {:error, :not_found} = ChangesetStore.fetch_candidate(store, key)
    File.rm!(lock)
    assert {:ok, ^key} = ChangesetStore.put_candidate(store, input)

    File.write!(lock, "", [:exclusive])
    assert {:error, {:git_failed, _}} = ChangesetStore.hold_candidate(store, key, "unknown")
    assert {:ok, %{status: :recorded}} = ChangesetStore.fetch_candidate(store, key)
    File.rm!(lock)
    assert :ok = ChangesetStore.hold_candidate(store, key, "unknown")
    assert {:ok, %{status: {:held, "unknown"}}} = ChangesetStore.fetch_candidate(store, key)
  end

  test "concurrent retries converge on one receipt and preserve the first hold", ctx do
    %{store: store} = ctx

    assert [{:ok, {:ok, key}}, {:ok, {:ok, key}}] =
             [ctx.alice, ctx.alice]
             |> Task.async_stream(&ChangesetStore.intake(store, &1))
             |> Enum.to_list()

    {input, ^key, _} = record_members(ctx)
    assert {:ok, candidate} = ChangesetStore.put_candidate(store, input)

    outcomes =
      ["receipt unavailable", "dispatch uncertain"]
      |> Task.async_stream(&ChangesetStore.hold_candidate(store, candidate, &1))
      |> Enum.to_list()

    assert Enum.sort(outcomes) == [{:ok, :ok}, {:ok, {:error, :already_held}}]
    assert {:ok, %{status: {:held, reason}}} = ChangesetStore.fetch_candidate(store, candidate)
    assert reason in ["receipt unavailable", "dispatch uncertain"]
  end

  test "recovery fails closed on a malformed record", ctx do
    %{store: store, durable: durable} = ctx
    {input, alice, _} = record_members(ctx)
    assert {:ok, key} = ChangesetStore.put_candidate(store, input)
    ref = record_ref(durable, :candidates, key)
    metadata = git(durable, ["rev-parse", ref])
    git(durable, ["update-ref", ref, input.head])

    assert {:error, :invalid_record} = ChangesetStore.recover(store)
    assert {:error, :invalid_record} = ChangesetStore.put_candidate(store, input)
    assert {:error, :invalid_record} = ChangesetStore.hold_candidate(store, key, "unknown")

    git(durable, ["update-ref", ref, metadata])
    member_ref = record_ref(durable, :changesets, alice)
    git(durable, ["update-ref", member_ref, input.head])
    assert {:error, :invalid_record} = ChangesetStore.put_candidate(store, input)
    git(durable, ["update-ref", "-d", member_ref])
    assert {:error, :invalid_record} = ChangesetStore.recover(store)
  end

  test "a losing compare-and-set accepts the same durable hold", ctx do
    {input, _, _} = record_members(ctx)
    assert {:ok, key} = ChangesetStore.put_candidate(ctx.store, input)
    ref = record_ref(ctx.durable, :candidates, key)
    original = git(ctx.durable, ["rev-parse", ref])
    assert :ok = ChangesetStore.hold_candidate(ctx.store, key, "unknown outcome")
    winner = git(ctx.durable, ["rev-parse", ref])
    git(ctx.durable, ["update-ref", ref, original, winner])

    with_git_interceptor(ctx, replace_ref_and_fail(ref, winner), fn ->
      assert :ok = ChangesetStore.hold_candidate(ctx.store, key, "unknown outcome")
    end)

    assert git(ctx.durable, ["rev-parse", ref]) == winner
    assert {:ok, %{status: {:held, "unknown outcome"}}} = ChangesetStore.fetch_candidate(ctx.store, key)
  end

  test "a losing compare-and-set does not hide a corrupt replacement", ctx do
    {input, _, _} = record_members(ctx)
    assert {:ok, key} = ChangesetStore.put_candidate(ctx.store, input)
    ref = record_ref(ctx.durable, :candidates, key)

    with_git_interceptor(ctx, replace_ref_and_fail(ref, input.head), fn ->
      assert {:error, :invalid_record} = ChangesetStore.hold_candidate(ctx.store, key, "unknown outcome")
    end)

    assert git(ctx.durable, ["rev-parse", ref]) == input.head
    assert {:error, :invalid_record} = ChangesetStore.recover(ctx.store)
  end

  test "ambiguous exact-ref read fails closed instead of choosing a record", ctx do
    assert {:ok, key} = ChangesetStore.intake(ctx.store, ctx.alice)

    with_git_interceptor(
      ctx,
      """
      if [ "$arg" = for-each-ref ]; then
        "$real" "$@" || exit $?
        exec "$real" "$@"
      fi
      """,
      fn ->
        assert {:error, :invalid_record} = ChangesetStore.fetch_changeset(ctx.store, key)
        assert {:error, :invalid_record} = ChangesetStore.recover(ctx.store)
      end
    )
  end

  test "symbolic store refs and ancestry command errors do not produce receipts", ctx do
    assert {:ok, key} = ChangesetStore.intake(ctx.store, ctx.alice)
    ref = record_ref(ctx.durable, :changesets, key)
    oid = git(ctx.durable, ["rev-parse", ref])
    git(ctx.durable, ["update-ref", "refs/indirection", oid])
    git(ctx.durable, ["symbolic-ref", ref, "refs/indirection"])
    assert {:error, :invalid_record} = ChangesetStore.fetch_changeset(ctx.store, key)
    git(ctx.durable, ["update-ref", "--no-deref", ref, oid])

    with_git_interceptor(
      ctx,
      """
      if [ "$arg" = merge-base ]; then
        exit 128
      fi
      """,
      fn ->
        assert {:error, {:git_failed, 128}} = ChangesetStore.intake(ctx.store, ctx.bob)
      end
    )

    assert {:ok, %{changesets: changesets}} = ChangesetStore.recover(ctx.store)
    assert Map.keys(changesets) == [key]
  end

  test "malformed durable messages and invalid candidate metadata fail closed", ctx do
    {input, _, _} = record_members(ctx)
    assert {:ok, key} = ChangesetStore.put_candidate(ctx.store, input)
    assert {:ok, candidate} = ChangesetStore.fetch_candidate(ctx.store, key)
    ref = record_ref(ctx.durable, :candidates, key)

    messages = [
      <<1, 2, 3>>,
      :erlang.term_to_binary({1, Map.delete(candidate, :target)}),
      :erlang.term_to_binary({1, Map.delete(candidate, :status)}),
      :erlang.term_to_binary({1, %{candidate | status: "not a recognized status"}})
    ]

    for message <- messages do
      malformed = git(ctx.durable, ["commit-tree", candidate.tree, "-p", candidate.head, "-m", Base.encode64(message)])
      git(ctx.durable, ["update-ref", ref, malformed])
      assert {:error, :invalid_record} = ChangesetStore.fetch_candidate(ctx.store, key)
    end
  end

  defp replace_ref_and_fail(ref, oid) do
    """
    if [ "$arg" = update-ref ]; then
      "$real" --git-dir "$2" update-ref --no-deref '#{ref}' '#{oid}' || exit $?
      exit 1
    fi
    """
  end

  # Limit the PATH override to this synchronous test module. The interceptor
  # delegates all other calls to real Git, including metadata commits and
  # re-reading the exact retained reference after a lost compare-and-set.
  defp with_git_interceptor(ctx, intercept, operation) do
    dir = Path.join(Path.dirname(ctx.durable), "git-interceptor")
    File.mkdir_p!(dir)
    executable = Path.join(dir, "git")
    real = System.find_executable("git")
    path = System.fetch_env!("PATH")

    File.write!(executable, """
    #!/bin/sh
    real="#{real}"
    for arg do
      #{intercept}
    done
    exec "$real" "$@"
    """)

    File.chmod!(executable, 0o700)
    System.put_env("PATH", dir <> ":" <> path)

    try do
      operation.()
    after
      System.put_env("PATH", path)
    end
  end

  defp record_members(ctx) do
    assert {:ok, alice} = ChangesetStore.intake(ctx.store, ctx.alice)
    assert {:ok, bob} = ChangesetStore.intake(ctx.store, ctx.bob)
    {Map.put(ctx.candidate, :changesets, [alice, bob]), alice, bob}
  end

  defp record_ref(repo, kind, key) do
    [ref] =
      repo
      |> git(["for-each-ref", "--format=%(refname)", "refs/symphony/delivery/"])
      |> String.split("\n")
      |> Enum.filter(&String.ends_with?(&1, "/#{kind}/#{key}"))

    ref
  end

  defp commit(repo, name, author) do
    File.write!(Path.join(repo, name), name)
    git(repo, ["add", "--", name])
    git(repo, ["commit", "--author=#{author} <fixture@example.invalid>", "-m", name])
    git(repo, ["rev-parse", "HEAD"])
  end

  defp git(repo, args) do
    {output, status} =
      System.cmd("git", ["-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid" | args],
        cd: repo,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}],
        stderr_to_stdout: true
      )

    assert status == 0, "#{inspect(args)} failed: #{output}"
    String.trim(output)
  end
end
