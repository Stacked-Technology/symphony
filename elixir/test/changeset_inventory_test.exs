defmodule SymphonyElixir.ChangesetInventoryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{ChangesetInventory, ChangesetStore, DeliveryCycle, OperatorDeliveryAdapters}

  @scope %{repository: "fixture/delivery", target: "integration"}
  @encoded_scope %{"repository" => "fixture/delivery", "target" => "integration"}
  @ref "refs/heads/integration"
  @identity %{name: "Coordinator", email: "coordinator@example.invalid", timestamp: 1_800_000_000}
  @ops ~w(delivery_load delivery_validate delivery_failure delivery_claim delivery_reconcile delivery_finish)

  setup %{test: test} do
    dir = Path.join(System.tmp_dir!(), "worker-handoff-#{test}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    workspace = Path.join(dir, "worker")
    bare = Path.join(dir, "delivery.git")
    git(dir, ["init", "-b", "integration", workspace])
    git(dir, ["init", "--bare", bare])
    File.write!(Path.join(workspace, "old.txt"), "starter\n")
    base = commit(workspace, "initial base")
    git(bare, ["fetch", "--no-tags", "--", workspace, "integration:refs/heads/integration"])
    assert {:ok, store} = ChangesetStore.open(bare, @scope.repository)

    git(workspace, ["switch", "-c", "worker-branch"])
    git(workspace, ["mv", "old.txt", "new.txt"])
    worker_head = commit(workspace, "normal worker result")
    git(bare, ["fetch", "--no-tags", "--", workspace, "worker-branch:refs/fixture/worker"])
    %{dir: dir, bare: bare, workspace: workspace, base: base, worker_head: worker_head, store: store}
  end

  test "an existing admission starts with no work; the next tick picks up exact retained worker output", ctx do
    settings = Map.merge(@scope, %{mode: :local_first, scope: @scope, batch_size: 4})
    path = Path.join(ctx.dir, "trusted-queue.json")
    row = worker_row("job", "stable-attempt-1", ["earlier"])
    File.write!(path, Jason.encode!(snapshot(ctx, [row], ["earlier"], [])))
    adapters = delivery_adapters(ctx, path)

    assert :idle = DeliveryCycle.tick(settings, adapters)
    refute_received {:publication, _}

    # Fixture stands in for the pinned success hook after completed worker
    # turns; the operator never edits the admission or manually queues a SHA.
    File.write!(path, Jason.encode!(snapshot(ctx, [Map.put(row, "completed_commit", ctx.worker_head)], ["earlier"], [])))
    assert {:published, "fixture-pr"} = DeliveryCycle.tick(settings, adapters)
    assert_received {:publication, %{candidate: %{changesets: [head], base: base}, validation_key: "proof-1"}}
    assert head == ctx.worker_head
    assert base == ctx.base

    assert {:ok, %{changesets: records}} = ChangesetStore.recover(ctx.store)
    assert [%{head: ^head, base: ^base, worker: "stable-attempt-1", target: @ref}] = Map.values(records)

    assert {:ready, %{eligible: [%{paths: ["new.txt", "old.txt"], commit: ^head}]}} = adapters.load.(@scope, 128)
  end

  test "intake alone does not grant admission, durable exclusions and completions stay out", ctx do
    assert {:ok, key} = intake(ctx, "stable-attempt-1")
    base = ctx.base
    assert {:ready, %{eligible: [], base: ^base}} = load(ctx, [])
    row = worker_row("allowed", "stable-attempt-1", ["done"])
    completed = key_row("done", key)
    excluded = key_row("excluded", String.duplicate("0", 64))

    assert {:ready, %{eligible: [entry], completed: done}} =
             ChangesetInventory.load(ctx.store, @scope, snapshot(ctx, [row, completed, excluded], ["done"], ["excluded"]), 128)

    assert entry == %{
             id: "allowed",
             commit: ctx.worker_head,
             paths: ["new.txt", "old.txt"],
             dependencies: ["done"],
             priority: 4
           }

    assert done == MapSet.new(["done"])

    assert {:ready, %{eligible: [%{id: "direct"}]}} = load(ctx, [key_row("direct", key)])
  end

  test "scope and exact local target are checked before selecting work", ctx do
    assert {:ok, key} = intake(ctx, "attempt")
    row = key_row("job", key)
    assert {:error, :unverified} = ChangesetInventory.load(ctx.store, %{@scope | repository: "other/repo"}, snapshot(ctx, [row]), 128)
    assert {:error, :unverified} = ChangesetInventory.load(ctx.store, %{@scope | target: "missing"}, snapshot(ctx, [row]), 128)
    assert {:error, :target_unverified} = ChangesetStore.verify_target(ctx.store, %{@scope | target: "HEAD"}, ctx.base)
    assert {:error, :target_unverified} = ChangesetStore.verify_target(ctx.store, @scope, "bad")

    git(ctx.bare, ["update-ref", @ref, ctx.worker_head])
    assert {:error, :unverified} = load(ctx, [row])
  end

  test "malformed and ambiguous records do not become eligible", ctx do
    assert {:ok, key} = intake(ctx, "attempt")
    assert {:ok, duplicate_commit} = intake(ctx, "different-attempt")
    key_row = key_row("one", key)
    worker_row = worker_row("other", "attempt")
    bad_key = String.duplicate("0", 64)

    for rows <- [
          [key_row, %{key_row | "id" => "duplicate-key"}],
          [key_row, %{worker_row | "id" => "one"}],
          [key_row("one", key), key_row("two", duplicate_commit)],
          [key_row("bad", bad_key)],
          [Map.put(key_row, "priority", 1001)],
          [Map.put(key_row, "key", "not-a-key")],
          [Map.delete(key_row, "key") |> Map.put("wrong", "no")],
          [Map.put(worker_row, "worker", "bad\nvalue")],
          [Map.put(worker_row, "completed_commit", "invalid")],
          [Map.put(worker_row, "completed_commit", ctx.base)]
        ] do
      assert {:error, :unverified} = load(ctx, rows)
    end

    assert {:error, :unverified} = ChangesetInventory.load(ctx.store, @scope, snapshot(ctx, [key_row], ["same"], ["same"]), 128)

    assert {:error, :unverified} =
             ChangesetInventory.load(ctx.store, @scope, snapshot(ctx, [key_row], nil), 128)

    assert {:error, :unverified} = ChangesetInventory.load(ctx.store, @scope, snapshot(ctx, [key_row]), 0)
    assert {:error, :unverified} = load(ctx, [key_row("wrong", key), worker_row])
  end

  test "only completed exact imported objects can be recorded, and duplicate worker submissions hold", ctx do
    row = worker_row("job", "attempt")
    assert {:error, :unverified} = load(ctx, [Map.put(row, "completed_commit", String.duplicate("0", 40))])
    assert {:ok, _} = intake(ctx, "attempt")
    File.write!(Path.join(ctx.workspace, "another.txt"), "second\n")
    other_head = commit(ctx.workspace, "ambiguous worker result")
    git(ctx.bare, ["fetch", "--no-tags", "--", ctx.workspace, "worker-branch:refs/fixture/other"])
    assert {:ok, _} = ChangesetStore.intake(ctx.store, %{target: @ref, head: other_head, base: ctx.base, worker: "attempt"})
    assert {:error, :unverified} = load(ctx, [row])
  end

  test "irrelevant target refs cannot count, and unsupported path encodings fail closed", ctx do
    assert {:ok, _} =
             ChangesetStore.intake(ctx.store, %{target: "refs/heads/other", head: ctx.worker_head, base: ctx.base, worker: "attempt"})

    assert {:ready, %{eligible: []}} = load(ctx, [worker_row("job", "attempt")])
    assert {:error, :changeset_unverified} = ChangesetStore.submitted_workers(ctx.store, %{}, ctx.base, MapSet.new())

    File.write!(Path.join(ctx.workspace, "unsupported\npath.txt"), "added
")
    head = commit(ctx.workspace, "unsupported path")
    git(ctx.bare, ["fetch", "--no-tags", "--", ctx.workspace, "worker-branch:refs/fixture/path"])
    row = Map.put(worker_row("job", "attempt"), "completed_commit", head)
    assert {:error, :unverified} = load(ctx, [row])
  end

  test "unreadable durable submissions never disappear as an empty admission", ctx do
    assert {:ok, _} = intake(ctx, "attempt")
    ref = git(ctx.bare, ["for-each-ref", "--format=%(refname)", "refs/symphony/delivery"])
    git(ctx.bare, ["update-ref", ref, ctx.worker_head])
    assert {:error, :unverified} = load(ctx, [worker_row("job", "attempt")])
    assert {:error, :target_unverified} = ChangesetStore.verify_target(ctx.store, %{}, ctx.base)
  end

  defp load(ctx, admissions) do
    ChangesetInventory.load(ctx.store, @scope, snapshot(ctx, admissions), 128)
  end

  defp snapshot(ctx, admissions, completed \\ [], excluded \\ []) do
    %{
      "scope" => @encoded_scope,
      "status" => "ready",
      "base" => ctx.base,
      "admitted" => admissions,
      "completed" => completed,
      "excluded" => excluded
    }
  end

  defp worker_row(id, worker, deps \\ []),
    do: %{"id" => id, "worker" => worker, "dependencies" => deps, "priority" => 4}

  defp key_row(id, key), do: %{"id" => id, "key" => key, "dependencies" => [], "priority" => 4}

  defp intake(ctx, worker),
    do: ChangesetStore.intake(ctx.store, %{target: @ref, head: ctx.worker_head, base: ctx.base, worker: worker})

  defp delivery_adapters(ctx, path) do
    config =
      Map.merge(@scope, %{
        checkout: ctx.bare,
        changeset_inventory: ctx.store,
        candidate_namespace: "candidate",
        actor_id: 42,
        publication: self(),
        identity: @identity,
        gh_path: "/unused/gh"
      })

    plan = %{operations: @ops}

    assert {:ok, callbacks} =
             OperatorDeliveryAdapters.build(config, plan, fn ^plan, op, params -> launcher(op, params, path) end)

    assert {:error, :invalid_delivery_adapter_settings} =
             OperatorDeliveryAdapters.build(%{config | changeset_inventory: nil}, plan)

    receiver = self()

    %{
      callbacks
      | publish: fn @scope, intent ->
          send(receiver, {:publication, intent})
          {:accepted, "fixture-pr"}
        end,
        finish: fn @scope, _intent, {:accepted, "fixture-pr"} -> :ok end
    }
  end

  defp launcher("delivery_load", %{"scope" => @encoded_scope, "limit" => 128}, path),
    do: {:ok, path |> File.read!() |> Jason.decode!()}

  defp launcher("delivery_validate", params, _),
    do: {:ok, Map.merge(params, %{"status" => "passed", "key" => "proof-1"})}

  defp launcher("delivery_claim", params, _),
    do: {:ok, Map.put(params, "status", "claimed")}

  defp commit(repo, message) do
    git(repo, ["add", "-A"])
    git(repo, ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", message])
    git(repo, ["rev-parse", "HEAD"])
  end

  defp git(repo, args) do
    {value, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
    String.trim(value)
  end
end
