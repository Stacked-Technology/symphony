defmodule SymphonyElixir.BatchDeliveryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.BatchDelivery
  alias SymphonyElixir.Config.Schema

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-batch-test-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(root) end)

    git(repo, ["init", "-b", "main"])
    write_and_commit(repo, "shared", "original", "Base", "base")
    base = git(repo, ["rev-parse", "HEAD"])
    context = %{root: root, repo: repo, base: base}
    a = task(context, "Alice", "alpha", "alpha")
    b = task(context, "Bob", "beta", "beta")
    request = %{repository: repo, target_ref: "refs/heads/main", base: base, changesets: [a, b]}

    Map.merge(context, %{request: request, a: a, b: b})
  end

  test "validates both independently authored changes once and proposes the identical immutable SHA once", ctx do
    assert {:ok, %{head: "refs/heads/synthetic-release", base: "refs/heads/main"}} =
             BatchDelivery.run(
               ctx.request,
               fn checkout, sha ->
                 send(self(), {:validated, checkout, sha})
                 assert git(checkout, ["rev-parse", "HEAD"]) == sha
                 assert File.read!(Path.join(checkout, "alpha")) == "alpha"
                 assert File.read!(Path.join(checkout, "beta")) == "beta"
                 :ok
               end,
               fn candidate ->
                 ref = "refs/heads/synthetic-release"

                 commands = "verify #{candidate.target_ref} #{candidate.base}\ncreate #{ref} #{candidate.sha}\n"
                 {_output, 0} = System.cmd("sh", ["-c", ~S(printf %s "$1" | git update-ref --stdin), "sh", commands], cd: candidate.repository)

                 send(self(), {:proposed, candidate})
                 {:ok, %{head: ref, base: candidate.target_ref}}
               end
             )

    assert_received {:validated, checkout, sha}
    assert_received {:proposed, %{sha: ^sha, base: base, changesets: [a, b], target_ref: "refs/heads/main"}}
    assert {base, a, b} == {ctx.base, ctx.a, ctx.b}
    refute_received {:validated, _, _}
    refute_received {:proposed, _}
    refute File.exists?(checkout)
    assert git(ctx.repo, ["rev-parse", "main"]) == base
    assert git(ctx.repo, ["rev-parse", "synthetic-release"]) == sha
    assert git(ctx.repo, ["show", "-s", "--format=%an", a]) == "Alice"
    assert git(ctx.repo, ["show", "-s", "--format=%an", b]) == "Bob"
    assert git(ctx.repo, ["merge-base", sha, a]) == a
    assert git(ctx.repo, ["merge-base", sha, b]) == b
  end

  test "failed validation does not publish", ctx do
    assert BatchDelivery.run(ctx.request, fn _, _ -> {:error, :tests_failed} end, &unexpected_publish/1) ==
             {:error, :tests_failed}
  end

  test "either opt-in workflow mode uses the same immutable candidate contract", ctx do
    for mode <- ["batch_pr", "local_first"] do
      assert {:ok, settings} = Schema.parse(%{"delivery" => %{"mode" => mode}})

      validate = fn checkout, sha ->
        assert git(checkout, ["rev-parse", "HEAD"]) == sha
        send(self(), {:validated, sha})
        :ok
      end

      publish = fn candidate -> {:ok, candidate} end

      assert {:ok, %{sha: sha, base: base, changesets: changesets}} =
               BatchDelivery.run(settings.delivery.mode, ctx.request, validate, publish)

      assert_received {:validated, ^sha}
      refute_received {:validated, _}
      assert base == ctx.base
      assert changesets == ctx.request.changesets
      assert git(ctx.repo, ["rev-parse", "main"]) == base
    end
  end

  test "an omitted or explicit traditional PR mode never starts a batch", ctx do
    for config <- [%{}, %{"delivery" => %{"mode" => "traditional_pr"}}] do
      assert {:ok, settings} = Schema.parse(config)
      assert settings.delivery.mode == :traditional_pr

      assert BatchDelivery.run(settings.delivery.mode, ctx.request, &unexpected_validation/2, &unexpected_publish/1) ==
               {:error, :batch_delivery_disabled}
    end
  end

  test "conflicting changes do not validate or publish", ctx do
    a = task(ctx, "ConflictOne", "shared", "change 1")
    b = task(ctx, "ConflictTwo", "shared", "change 2")

    assert BatchDelivery.run(%{ctx.request | changesets: [a, b]}, &unexpected_validation/2, &unexpected_publish/1) ==
             {:error, :conflict}
  end

  test "a stale base is rejected before validation", ctx do
    write_and_commit(ctx.repo, "ahead", "moving base", "Base", "advance")
    assert BatchDelivery.run(ctx.request, &unexpected_validation/2, &unexpected_publish/1) == {:error, :stale_base}
  end

  test "a base advancing during validation is not published", ctx do
    validate = fn _, _ ->
      write_and_commit(ctx.repo, "ahead", "moving base", "Base", "advance")
      :ok
    end

    assert BatchDelivery.run(ctx.request, validate, &unexpected_publish/1) == {:error, :stale_base}
  end

  test "mutating tracked checkout files or switching its commit prevents publication", ctx do
    modify = fn checkout, _ ->
      File.write!(Path.join(checkout, "alpha"), "unvalidated content")
      :ok
    end

    switch = fn checkout, _ ->
      git(checkout, ["checkout", "--detach", ctx.base])
      :ok
    end

    for validate <- [modify, switch] do
      assert BatchDelivery.run(ctx.request, validate, &unexpected_publish/1) == {:error, :candidate_changed}
    end
  end

  test "only full, distinct changeset SHAs from the target base are allowed", ctx do
    for changesets <- [[ctx.a, ctx.a], [ctx.a, "main"], [ctx.a]] do
      assert BatchDelivery.run(%{ctx.request | changesets: changesets}, &unexpected_validation/2, &unexpected_publish/1) ==
               {:error, :invalid_request}
    end

    assert BatchDelivery.run(
             %{ctx.request | changesets: [ctx.a, ctx.base]},
             &unexpected_validation/2,
             &unexpected_publish/1
           ) == {:error, :changesets_must_be_direct_children_of_base}
  end

  test "publisher gets the expected base and its rejection is not retried", ctx do
    publish = fn candidate ->
      send(self(), {:attempt, candidate.base})
      {:error, :remote_base_changed}
    end

    assert BatchDelivery.run(ctx.request, fn _, _ -> :ok end, publish) == {:error, :remote_base_changed}
    assert_received {:attempt, base}
    assert base == ctx.base
    refute_received {:attempt, _}
  end

  defp unexpected_publish(_), do: flunk("unexpected publication")
  defp unexpected_validation(_, _), do: flunk("unexpected validation")

  defp task(ctx, author, path, contents) do
    checkout = Path.join(ctx.root, author)
    git(ctx.repo, ["worktree", "add", "--detach", checkout, ctx.base])
    write_and_commit(checkout, path, contents, author, "Complete task")
    git(checkout, ["rev-parse", "HEAD"])
  end

  defp write_and_commit(repo, path, content, author, message) do
    File.write!(Path.join(repo, path), content)
    git(repo, ["add", "--", path])
    git(repo, ["-c", "user.name=" <> author, "-c", "user.email=" <> author <> "@example.test", "commit", "-m", message])
  end

  defp git(repo, args) do
    {out, 0} =
      System.cmd("git", ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null" | args],
        cd: repo,
        stderr_to_stdout: true
      )

    String.trim(out)
  end
end
