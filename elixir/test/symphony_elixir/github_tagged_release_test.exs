defmodule SymphonyElixir.GitHubTaggedReleaseTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.TaggedRelease
  alias SymphonyElixir.ReleaseManifest

  @moduletag :tmp_dir
  @repo "ExampleOrg/repo"
  @head String.duplicate("a", 40)
  @tree String.duplicate("b", 40)
  @tag_oid String.duplicate("c", 40)
  @artifact String.duplicate("d", 64)

  defmodule Provider do
    @behaviour TaggedRelease.Provider

    @impl true
    def observe(agent, _plan) do
      case Agent.get(agent, &Map.get(&1, :read, {:ok, &1.snapshot})) do
        :raise -> raise "read failed"
        :exit -> exit(:read_failed)
        result -> result
      end
    end

    @impl true
    def with_frozen_scope(agent, _plan, action) do
      if Agent.get(agent, &Map.get(&1, :freeze, true)), do: action.(), else: {:hold, :not_frozen}
    end

    @impl true
    def create_tag(agent, plan) do
      Agent.update(agent, fn data ->
        data = %{data | writes: data.writes ++ [:tag]}
        if Map.get(data, :write_tag, true), do: put_in(data.snapshot.tag, tag(plan)), else: data
      end)

      {:error, :response_lost}
    end

    @impl true
    def create_release(agent, plan, oid) do
      Agent.update(agent, fn data ->
        ^oid = data.snapshot.tag.oid
        data = %{data | writes: data.writes ++ [:release]}
        if Map.get(data, :write_release, true), do: put_in(data.snapshot.releases, [release(plan)]), else: data
      end)

      {:error, :response_lost}
    end

    def tag(plan) do
      %{
        name: plan.tag,
        protected: true,
        type: :annotated,
        object_type: :commit,
        object: plan.commit,
        message: plan.annotation,
        oid: String.duplicate("c", 40)
      }
    end

    def release(plan) do
      %{tag: plan.tag, name: plan.tag, actor_id: plan.actor_id, body: plan.body, draft: false, prerelease: false, id: 17}
    end
  end

  setup %{tmp_dir: tmp} do
    {:ok, manifest} =
      ReleaseManifest.build(%{
        repository: @repo,
        target: "main",
        source: %{commit: @head, tree: @tree},
        tasks: [%{id: "Q-1", commits: [@head]}],
        validations: ["receipt"],
        artifacts: %{"z" => String.duplicate("e", 64), "a" => @artifact},
        previous: nil
      })

    snapshot = %{
      repository: @repo,
      target: "main",
      actor_id: 42,
      protected: true,
      merged: true,
      commit: @head,
      tree: @tree,
      tag: :missing,
      releases: []
    }

    provider = start_supervised!({Agent, fn -> %{snapshot: snapshot, writes: []} end}, id: :provider)

    opts = [
      repository: @repo,
      target: "main",
      actor_id: 42,
      manifest_lookup: fn id -> if id == manifest.id, do: {:ok, manifest}, else: :error end,
      provider: {Provider, provider},
      journal: Path.join(tmp, "tagged.dets")
    ]

    server = open(opts)
    request = %{tag: "v1.0.0", manifest_id: manifest.id, commit: @head, tree: @tree}
    %{server: server, provider: provider, opts: opts, request: request, manifest: manifest}
  end

  test "publishes each claimed stage once with a normalized body and verifies exact evidence", ctx do
    assert {:hold, :not_published} = TaggedRelease.reconcile(ctx.server, ctx.request)
    assert writes(ctx) == []
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.publish(ctx.server, ctx.request)
    assert writes(ctx) == [:tag, :release]
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.publish(ctx.server, ctx.request)
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.reconcile(ctx.server, ctx.request)
    assert writes(ctx) == [:tag, :release]
    %{snapshot: %{tag: tag, releases: [%{body: body}]}} = Agent.get(ctx.provider, & &1)
    assert tag.message == "Symphony release manifest #{ctx.manifest.id}\n"

    assert body ==
             "Manifest: `#{ctx.manifest.id}`\nSource: `#{@head}`\nTree: `#{@tree}`\n\n" <>
               "Artifacts (SHA-256):\n- `a`: `#{@artifact}`\n- `z`: `#{String.duplicate("e", 64)}`\n"

    Agent.update(ctx.provider, fn data ->
      [release] = data.snapshot.releases
      put_in(data.snapshot.releases, [%{release | id: 18}])
    end)

    assert {:hold, :conflicting_release} = TaggedRelease.reconcile(ctx.server, ctx.request)
    assert writes(ctx) == [:tag, :release]
  end

  test "never repeats a claimed absent tag across restart; read-only can then see an exact tag", ctx do
    Agent.update(ctx.provider, &Map.put(&1, :write_tag, false))
    assert {:hold, :reconcile_required} = TaggedRelease.publish(ctx.server, ctx.request)
    server = restart(ctx.opts)
    assert {:hold, :reconcile_required} = TaggedRelease.publish(server, ctx.request)
    assert {:hold, :reconcile_required} = TaggedRelease.reconcile(server, ctx.request)
    assert writes(ctx) == [:tag]

    actual = Provider.tag(%{tag: ctx.request.tag, commit: @head, annotation: "Symphony release manifest #{ctx.manifest.id}\n"})
    Agent.update(ctx.provider, &put_in(&1.snapshot.tag, %{actual | type: :lightweight}))
    assert {:hold, :conflicting_tag} = TaggedRelease.publish(server, ctx.request)
    Agent.update(ctx.provider, &put_in(&1.snapshot.tag, actual))
    assert {:hold, :reconcile_required} = TaggedRelease.reconcile(server, ctx.request)
    assert writes(ctx) == [:tag]
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.publish(server, ctx.request)
    assert writes(ctx) == [:tag, :release]
  end

  test "never repeats a claimed absent release; later read verifies without mutating", ctx do
    Agent.update(ctx.provider, &Map.put(&1, :write_release, false))
    assert {:hold, :reconcile_required} = TaggedRelease.publish(ctx.server, ctx.request)
    server = restart(ctx.opts)
    assert {:hold, :reconcile_required} = TaggedRelease.publish(server, ctx.request)

    body =
      "Manifest: `#{ctx.manifest.id}`\nSource: `#{@head}`\nTree: `#{@tree}`\n\n" <>
        "Artifacts (SHA-256):\n- `a`: `#{@artifact}`\n- `z`: `#{String.duplicate("e", 64)}`\n"

    expected = Provider.release(%{tag: ctx.request.tag, actor_id: 42, body: body})
    Agent.update(ctx.provider, &put_in(&1.snapshot.releases, [%{expected | draft: true}]))
    assert {:hold, :conflicting_release} = TaggedRelease.reconcile(server, ctx.request)
    Agent.update(ctx.provider, &put_in(&1.snapshot.releases, [expected, expected]))
    assert {:hold, :conflicting_release} = TaggedRelease.reconcile(server, ctx.request)
    Agent.update(ctx.provider, &put_in(&1.snapshot.releases, [expected]))
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.reconcile(server, ctx.request)
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.publish(server, ctx.request)
    assert writes(ctx) == [:tag, :release]
  end

  test "holds stale, unauthenticated or unfrozen scope without any writes", ctx do
    for request <- [
          %{},
          %{ctx.request | tag: "refs/tags/v1.0.0"},
          %{ctx.request | manifest_id: String.duplicate("1", 64)},
          %{ctx.request | tree: @head}
        ] do
      assert {:hold, :unverified_manifest} = TaggedRelease.publish(ctx.server, request)
    end

    original = Agent.get(ctx.provider, & &1.snapshot)
    Agent.update(ctx.provider, &put_in(&1.snapshot.actor_id, 7))
    assert {:hold, :unverified_source} = TaggedRelease.publish(ctx.server, ctx.request)
    Agent.update(ctx.provider, &put_in(&1.snapshot, %{original | merged: false}))
    assert {:hold, :unverified_source} = TaggedRelease.publish(ctx.server, ctx.request)
    Agent.update(ctx.provider, &put_in(&1.snapshot, %{original | commit: @tree}))
    assert {:hold, :stale_or_incomplete_source} = TaggedRelease.publish(ctx.server, ctx.request)
    Agent.update(ctx.provider, &Map.merge(&1, %{snapshot: original, freeze: false}))
    assert {:hold, :not_frozen} = TaggedRelease.publish(ctx.server, ctx.request)
    assert writes(ctx) == []
  end

  test "holds a competing existing tag, changed intent, and provider exceptions", ctx do
    Agent.update(ctx.provider, &put_in(&1.snapshot.tag, %{}))
    assert {:hold, :conflicting_release} = TaggedRelease.publish(ctx.server, ctx.request)
    Agent.update(ctx.provider, &put_in(&1.snapshot.tag, :missing))
    assert {:ok, %{tag_oid: @tag_oid, release_id: 17}} = TaggedRelease.publish(ctx.server, ctx.request)
    other = ReleaseManifest.build(%{ctx.manifest | artifacts: %{"other" => @artifact}}) |> elem(1)

    opts =
      Keyword.put(ctx.opts, :manifest_lookup, fn _ -> {:ok, other} end)

    server = restart(opts)
    assert {:hold, :journal_conflict} = TaggedRelease.publish(server, %{ctx.request | manifest_id: other.id})

    for error <- [:raise, :exit] do
      Agent.update(ctx.provider, &Map.put(&1, :read, error))
      assert {:hold, :publication_unavailable} = TaggedRelease.reconcile(server, %{ctx.request | manifest_id: other.id})
    end

    assert writes(ctx) == [:tag, :release]
  end

  test "malformed durable evidence holds without reissuing a write", ctx do
    assert {:ok, %{tag_oid: @tag_oid}} = TaggedRelease.publish(ctx.server, ctx.request)
    assert :ok = stop_supervised(:journal)

    {:ok, table} = :dets.open_file(:tagged_release_test, file: String.to_charlist(ctx.opts[:journal]))
    key = {String.downcase(@repo), ctx.request.tag}
    [{^key, {1, fingerprint, {:confirmed, @tag_oid, 17}}}] = :dets.lookup(table, key)
    :ok = :dets.insert(table, {key, {1, fingerprint, {:confirmed, "bad-oid", 17}}})
    :ok = :dets.close(table)

    server = open(ctx.opts)
    assert {:hold, :journal_conflict} = TaggedRelease.publish(server, ctx.request)
    assert writes(ctx) == [:tag, :release]
  end

  test "rejects invalid configuration before opening an owner journal", ctx do
    assert :ok = stop_supervised(:journal)

    assert {:error, {:tagged_release_unavailable, _}} =
             start_supervised({TaggedRelease, Keyword.put(ctx.opts, :actor_id, 0)}, id: :journal)
  end

  defp open(opts), do: start_supervised!({TaggedRelease, opts}, id: :journal)

  defp restart(opts) do
    :ok = stop_supervised(:journal)
    open(opts)
  end

  defp writes(ctx), do: Agent.get(ctx.provider, & &1.writes)
end
