defmodule SymphonyElixir.ReleaseWorkflowTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.TaggedRelease
  alias SymphonyElixir.{ReleaseWorkflow, ValidationReuse}

  @repo "fixture/release-app"
  @target "main"
  @actor 17
  @scope %{repository: @repo, target: @target}
  @web "web"
  @docs "docs"

  defmodule Fixture do
    @behaviour TaggedRelease.Provider
    @behaviour ReleaseWorkflow.Deployment

    @impl TaggedRelease.Provider
    def with_frozen_scope(fixture, _plan, fun) do
      {mode, delay} = Agent.get(fixture, &{&1.tag_mode, &1.publish_delay})
      Process.sleep(delay)

      case mode do
        :malformed_ack -> {:ok, %{}}
        :invented_receipt -> {:ok, %{tag_oid: String.duplicate("a", 40), release_id: 1}}
        _ -> fun.()
      end
    end

    @impl TaggedRelease.Provider
    def observe(fixture, plan) do
      Agent.get(fixture, fn state ->
        {:ok,
         Map.merge(state.head, %{
           repository: "fixture/release-app",
           target: "main",
           actor_id: 17,
           protected: true,
           merged: true,
           tag: Map.get(state.tags, plan.tag, :missing),
           releases: Map.get(state.releases, plan.tag, [])
         })}
      end)
    end

    @impl TaggedRelease.Provider
    def create_tag(fixture, plan) do
      Agent.update(fixture, fn state ->
        state = log(state, {:tag, plan})
        if state.tag_mode == :missing, do: state, else: put_tag(state, plan)
      end)
    end

    @impl TaggedRelease.Provider
    def create_release(fixture, plan, oid) do
      Agent.update(fixture, fn state ->
        release = %{id: state.next_release_id, tag: plan.tag, name: plan.tag, actor_id: 17, draft: false, prerelease: false, body: plan.body}

        state
        |> log({:release, plan, oid})
        |> Map.update!(:next_release_id, &(&1 + 1))
        |> Map.update!(:releases, &Map.put(&1, plan.tag, [release]))
      end)
    end

    def put_tag(state, plan) do
      oid = :sha |> :crypto.hash(plan.annotation) |> Base.encode16(case: :lower)
      tag = %{oid: oid, name: plan.tag, protected: true, type: :annotated, object_type: :commit, object: plan.commit, message: plan.annotation}
      put_in(state.tags[plan.tag], tag)
    end

    @impl ReleaseWorkflow.Deployment
    def fetch(fixture, scope, digest) do
      Agent.get_and_update(fixture, fn state ->
        {Map.fetch(state.archive, digest), log(state, {:fetch, scope, digest})}
      end)
    end

    @impl ReleaseWorkflow.Deployment
    def observe(fixture, scope, attempt) do
      Agent.get(fixture, fn state ->
        case Map.get(state.attempts, attempt) do
          :pending -> {:error, :in_flight}
          :unbound -> {:ok, Map.merge(observation(state, scope), %{attempt: nil, outcome: :current})}
          outcome -> {:ok, Map.merge(observation(state, scope), %{attempt: attempt, outcome: outcome || :current})}
        end
      end)
    end

    @impl ReleaseWorkflow.Deployment
    def deploy(fixture, request, bytes) do
      mode =
        Agent.get_and_update(fixture, fn state ->
          live = observation(state, request.expected.scope)
          true = live == Map.drop(request.expected, [:attempt, :outcome])
          mode = state.deploy_mode
          state = log(state, {:deploy, request, bytes})
          {mode, apply_mode(state, request, mode)}
        end)

      if mode == :lost_reply, do: exit(:transport_timeout), else: :unconfirmed
    end

    def apply_mode(state, request, mode) when mode in [:pending, :unbound], do: put_in(state.attempts[request.attempt], mode)
    def apply_mode(state, request, :reject), do: put_in(state.attempts[request.attempt], :not_applied)

    def apply_mode(state, request, mode) do
      current = observation(state, request.expected.scope)
      health = if mode == :unhealthy, do: :unhealthy, else: :healthy
      revision = to_string(String.to_integer(current.revision) + 1)
      updated = %{current | revision: revision, artifact: request.artifact, health: health}

      state
      |> put_in([:live, current.scope.destination], updated)
      |> put_in([:attempts, request.attempt], {:applied, revision})
    end

    defp observation(state, scope) do
      Map.get(state.live, scope.destination, %{scope: scope, revision: "0", artifact: nil, health: :empty})
    end

    defp log(state, entry), do: %{state | events: state.events ++ [entry]}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-release-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    fixture_state = %{
      head: %{},
      tags: %{},
      releases: %{},
      next_release_id: 1,
      events: [],
      evidence: %{},
      archive: %{},
      live: %{},
      attempts: %{},
      tag_mode: :normal,
      publish_delay: 0,
      deploy_mode: :healthy
    }

    fixture = start_supervised!({Agent, fn -> fixture_state end})

    tagged = [
      repository: @repo,
      target: @target,
      actor_id: @actor,
      manifest_lookup: &ReleaseWorkflow.lookup/3,
      provider: {Fixture, fixture},
      journal: Path.join(root, "tags.dets")
    ]

    workflow = [
      repository: @repo,
      target: @target,
      read_evidence: fn scope, source -> Agent.get(fixture, &Map.fetch(&1.evidence, {scope, source})) end,
      journal: Path.join(root, "releases.dets"),
      components: %{@web => policy(fixture, "fixture/web"), @docs => :record_only}
    ]

    start_supervised!({TaggedRelease, tagged})
    server = start_supervised!({ReleaseWorkflow, workflow})
    %{server: server, fixture: fixture, tagged: tagged, workflow: workflow}
  end

  test "publishes an exact attested tag and promotes only configured artifacts", ctx do
    {source, evidence, bytes} = prepare(ctx, 1)
    assert {:hold, :no_deployment} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    refute inspect(:sys.get_status(ctx.server)) =~ "read_evidence"
    assert {:hold, :unverified_release_artifact} = ReleaseWorkflow.promote(ctx.server, String.duplicate("a", 64), @web)

    assert {:ok, release} = publish(ctx, source, "v1")
    assert %{manifest: manifest, tag: "v1", publication: %{tag_oid: oid, release_id: 1}} = release
    assert manifest.source == source
    assert manifest.tasks == evidence.tasks
    assert manifest.validations == Enum.sort(Enum.map(evidence.receipts, & &1.key))
    assert manifest.artifacts == %{@web => ValidationReuse.digest(bytes.web), @docs => ValidationReuse.digest(bytes.docs)}
    assert :error = ReleaseWorkflow.lookup(manifest.id, "v1", self())
    assert {:hold, :unverified_manifest} = TaggedRelease.publish(TaggedRelease, Map.merge(source, %{tag: "alias", manifest_id: manifest.id}))
    assert {:hold, :release_conflict} = publish(ctx, source, "alias")
    assert {:ok, ^release} = publish(ctx, source, "v1")

    assert [
             {:tag, %{commit: commit, tree: tree, annotation: annotation}},
             {:release, %{body: body}, ^oid}
           ] = events(ctx)

    assert %{commit: ^commit, tree: ^tree} = source
    assert String.contains?(annotation, manifest.id)
    assert Enum.all?(Map.values(manifest.artifacts), &String.contains?(body, &1))

    assert {:hold, :component_record_only} = ReleaseWorkflow.promote(ctx.server, manifest.id, @docs)
    assert {:hold, :component_record_only} = ReleaseWorkflow.promote(ctx.server, manifest.id, "unknown")
    assert {:ok, artifact} = ReleaseWorkflow.promote(ctx.server, manifest.id, @web)
    assert artifact == %{manifest_id: manifest.id, digest: manifest.artifacts[@web]}
    assert {:ok, ^artifact} = ReleaseWorkflow.promote(ctx.server, manifest.id, @web)
    assert {:ok, ^artifact} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    assert [{request, payload}] = deployments(ctx)
    assert %{operation: :promote, release: ^release, artifact: ^artifact} = request
    assert %{artifact: nil, health: :empty} = request.expected
    assert payload == bytes.web
  end

  test "withholds a release when any validation identity or artifact digest is unconfirmed", ctx do
    {source, evidence, _} = prepare(ctx, 1)
    [first, second] = evidence.receipts
    other = %{source | tree: String.duplicate("f", 40)}

    for invalid <- [
          %{evidence | scope: %{@scope | target: "other"}},
          %{evidence | source: other},
          %{evidence | receipts: []},
          %{evidence | receipts: :unavailable},
          %{evidence | receipts: [first | :incomplete]},
          %{evidence | receipts: [%{first | outcome: :failed}]},
          %{evidence | receipts: [%{first | repository: "foreign/repo"}]},
          %{evidence | receipts: [%{first | target: "other"}]},
          %{evidence | receipts: [%{first | source: other}]},
          %{evidence | receipts: [%{first | artifacts: :unavailable}]},
          %{evidence | receipts: [%{first | artifacts: %{@web => "malformed"}}]},
          %{evidence | receipts: [first, %{second | key: first.key}]},
          %{evidence | receipts: [first, %{second | artifacts: %{@web => String.duplicate("c", 64)}}]}
        ] do
      update(ctx, &put_in(&1.evidence[{@scope, source}], invalid))
      assert {:hold, :unverified_release_evidence} = publish(ctx, source, "v1")
      assert events(ctx) == []
    end

    assert {:hold, :invalid_release_request} = ReleaseWorkflow.publish(ctx.server, %{source: source})
    assert {:hold, :invalid_release_request} = publish(ctx, %{source | tree: "short"}, "v1")
    assert {:hold, :invalid_release_request} = publish(ctx, source, "refs/tags/v1")
  end

  test "the current protected source can reuse a tag after a stale request made no write claim", ctx do
    {source, _, _} = prepare(ctx, 1)
    {new_head, _, _} = prepare(ctx, 2)
    assert {:hold, :stale_or_incomplete_source} = publish(ctx, source, "v1")
    assert events(ctx) == []

    assert {:ok, %{manifest: manifest}} = publish(ctx, new_head, "v1")
    assert manifest.source == new_head
    assert {:hold, :release_conflict} = publish(ctx, source, "v1")
    update(ctx, &put_in(&1.evidence[{@scope, new_head}], nil))
    assert {:hold, :unverified_release_evidence} = publish(ctx, new_head, "v1")
    assert {:hold, :unverified_release_artifact} = ReleaseWorkflow.promote(ctx.server, manifest.id, @web)
    assert deployments(ctx) == []
  end

  test "an ambiguous tag write survives restarts and only advances from exact observation", ctx do
    {source, evidence, _} = prepare(ctx, 1)
    update(ctx, &%{&1 | tag_mode: :missing})
    assert {:hold, :reconcile_required} = publish(ctx, source, "v1")
    assert [{:tag, plan}] = events(ctx)
    assert {:hold, :unverified_release_artifact} = ReleaseWorkflow.promote(ctx.server, plan.manifest_id, @web)
    {new_head, _, _} = prepare(ctx, 2)
    assert {:hold, :release_conflict} = publish(ctx, new_head, "v1")
    update(ctx, &%{&1 | head: source})

    restarted = restart(ctx, tags: true)
    assert {:hold, :reconcile_required} = publish(restarted, source, "v1")
    assert [{:tag, ^plan}] = events(ctx)

    update(ctx, &Fixture.put_tag(&1, plan))
    update(ctx, &put_in(&1.evidence[{@scope, source}], nil))
    assert {:hold, :unverified_release_evidence} = publish(restarted, source, "v1")
    request = Map.merge(source, %{tag: "v1", manifest_id: plan.manifest_id})
    assert {:hold, :unverified_manifest} = TaggedRelease.publish(TaggedRelease, request)
    assert [{:tag, ^plan}] = events(ctx)

    update(ctx, &put_in(&1.evidence[{@scope, source}], evidence))
    assert {:ok, %{manifest: %{id: id}, publication: %{release_id: 1}} = release} = publish(restarted, source, "v1")
    assert id == plan.manifest_id
    assert {:ok, ^release} = publish(restart(restarted, tags: true), source, "v1")
    assert [{:tag, ^plan}, {:release, ^plan, _}] = events(ctx)
  end

  test "a missing tagged publisher leaves a durable stage without claiming publication", ctx do
    {source, evidence, _} = prepare(ctx, 1)
    stop_supervised!(TaggedRelease)

    assert {:hold, :publication_unavailable} = publish(ctx, source, "v1")
    assert events(ctx) == []

    update(ctx, &put_in(&1.evidence[{@scope, source}], nil))
    start_supervised!({TaggedRelease, ctx.tagged})
    assert {:hold, :unverified_release_evidence} = publish(ctx, source, "v1")
    assert events(ctx) == []

    receipts = Enum.map(evidence.receipts, &Map.update!(&1, :key, fn key -> "renewed-" <> key end))
    update(ctx, &put_in(&1.evidence[{@scope, source}], %{evidence | receipts: receipts}))
    assert {:ok, %{manifest: manifest, publication: %{release_id: 1}}} = publish(restart(ctx), source, "v1")
    assert manifest.validations == Enum.sort(Enum.map(receipts, & &1.key))
  end

  test "corrects the tag on an identical staged manifest only before a write is claimed", ctx do
    {source, _, _} = prepare(ctx, 1)
    stop_supervised!(TaggedRelease)

    assert {:hold, :publication_unavailable} = publish(ctx, source, "wrong")
    start_supervised!({TaggedRelease, ctx.tagged})
    assert {:ok, %{tag: "v1"}} = publish(ctx, source, "v1")
    assert {:hold, :release_conflict} = publish(ctx, source, "wrong")
    assert [{:tag, %{tag: "v1"}}, {:release, %{tag: "v1"}, _}] = events(ctx)
  end

  test "corrects two unpublished reservations only after both tags are unclaimed", ctx do
    {source, evidence, _} = prepare(ctx, 1)
    stop_supervised!(TaggedRelease)

    assert {:hold, :publication_unavailable} = publish(ctx, source, "v1")
    renewed = Enum.map(evidence.receipts, &Map.update!(&1, :key, fn key -> "new-" <> key end))
    update(ctx, &put_in(&1.evidence[{@scope, source}], %{evidence | receipts: renewed}))
    assert {:hold, :publication_unavailable} = publish(ctx, source, "wrong")
    start_supervised!({TaggedRelease, ctx.tagged})

    assert {:ok, %{tag: "v1", manifest: manifest}} = publish(ctx, source, "v1")
    assert manifest.validations == Enum.sort(Enum.map(renewed, & &1.key))
    assert [{:tag, %{tag: "v1"}}, {:release, %{tag: "v1"}, _}] = events(ctx)
  end

  test "the freeze response cannot claim publication without verified tagged journal evidence", ctx do
    {source, _, _} = prepare(ctx, 1)

    for mode <- [:malformed_ack, :invented_receipt] do
      update(ctx, &%{&1 | tag_mode: mode})
      assert {:hold, :publication_unavailable} = publish(ctx, source, "v1")
      assert events(ctx) == []
    end

    update(ctx, &%{&1 | tag_mode: :normal})
    assert {:ok, %{publication: %{release_id: 1}}} = publish(ctx, source, "v1")
  end

  test "a confirmed release will not republish or accept a changed release ID", ctx do
    {source, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: manifest, publication: %{release_id: 1}}} = publish(ctx, source, "v1")
    stop_supervised!(TaggedRelease)
    update(ctx, &%{&1 | releases: %{}, tags: %{}})

    replacement_journal = Path.join(Path.dirname(ctx.tagged[:journal]), "replacement-tags.dets")

    opts =
      Keyword.merge(ctx.tagged,
        journal: replacement_journal,
        manifest_lookup: fn _ -> {:ok, manifest} end
      )

    start_supervised!({TaggedRelease, opts})
    assert {:hold, :not_published} = publish(ctx, source, "v1")
    assert {:hold, :unverified_release_artifact} = ReleaseWorkflow.promote(ctx.server, manifest.id, @web)
    assert [_, _] = events(ctx)

    request = Map.merge(source, %{tag: "v1", manifest_id: manifest.id})
    assert {:ok, %{release_id: 2}} = TaggedRelease.publish(TaggedRelease, request)
    assert {:hold, :conflicting_release} = publish(ctx, source, "v1")
  end

  test "known publication drift blocks promotion until the same exact release is verified again", ctx do
    {source, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id}} = release} = publish(ctx, source, "v1")
    original = Agent.get(ctx.fixture, & &1.releases)
    {later, _, _} = prepare(ctx, 2)
    assert {:ok, ^release} = publish(ctx, source, "v1")
    update(ctx, &%{&1 | head: %{later | tree: "invalid"}, releases: %{}})
    assert {:hold, :stale_or_incomplete_source} = publish(ctx, source, "v1")
    update(ctx, &%{&1 | head: Map.delete(later, :tree)})
    assert {:hold, :stale_or_incomplete_source} = publish(ctx, source, "v1")
    update(ctx, &%{&1 | head: later})
    assert {:hold, :conflicting_release} = publish(ctx, source, "v1")

    ctx = restart(ctx, tags: true)
    assert {:hold, :unverified_release_artifact} = ReleaseWorkflow.promote(ctx.server, id, @web)
    update(ctx, &%{&1 | releases: original})
    assert {:ok, ^release} = publish(ctx, source, "v1")
    assert {:ok, %{manifest_id: ^id}} = ReleaseWorkflow.promote(ctx.server, id, @web)
  end

  test "keeps waiting for a bounded publication that exceeds the legacy five-second timeout", ctx do
    {source, _, _} = prepare(ctx, 1)
    update(ctx, &%{&1 | publish_delay: 5_025})
    assert {:ok, %{manifest: %{id: id}}} = publish(ctx, source, "v1")

    prepare(ctx, 2)
    assert {:ok, %{manifest_id: ^id}} = ReleaseWorkflow.promote(ctx.server, id, @web)
  end

  test "rejects missing or changed archive bytes before invoking the deployment hook", ctx do
    {source, _, bytes} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id, artifacts: %{@web => digest}}}} = publish(ctx, source, "v1")
    update(ctx, &update_in(&1.archive, fn archive -> Map.delete(archive, digest) end))
    assert {:hold, :artifact_unverified} = ReleaseWorkflow.promote(ctx.server, id, @web)
    update(ctx, &put_in(&1.archive[digest], "wrong bytes"))
    assert {:hold, :artifact_unverified} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert deployments(ctx) == []

    update(ctx, &put_in(&1.archive[digest], bytes.web))
    assert {:ok, %{digest: ^digest}} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert [_] = deployments(ctx)
  end

  test "a restarted workflow waits for exact terminal evidence and does not resubmit an ambiguous deploy", ctx do
    {source, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id}}} = publish(ctx, source, "v1")
    update(ctx, &%{&1 | deploy_mode: :pending})
    assert {:hold, :deployment_unconfirmed} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert [{request, _}] = deployments(ctx)

    ctx = restart(ctx)
    assert {:hold, :deployment_unconfirmed} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    update(ctx, &put_in(&1.attempts[request.attempt], :unbound))
    assert {:hold, :deployment_unconfirmed} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert {:hold, :deployment_unconfirmed} = rollback(ctx.server, id, id, "0", @web)
    assert [{^request, _}] = deployments(ctx)

    update(ctx, &Fixture.apply_mode(&1, request, :healthy))
    assert {:ok, %{manifest_id: ^id} = artifact} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    assert {:ok, ^artifact} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert [{^request, _}] = deployments(ctx)
  end

  test "an unchanged and settled claim permits a later explicit retry", ctx do
    {source, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id}}} = publish(ctx, source, "v1")
    update(ctx, &%{&1 | deploy_mode: :reject})
    assert {:hold, :deployment_not_applied} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert {:hold, :no_deployment} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)

    ctx = restart(ctx)
    update(ctx, &%{&1 | deploy_mode: :lost_reply})
    assert {:ok, %{manifest_id: ^id}} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert [{%{attempt: failed}, _}, {%{attempt: retried}, _}] = deployments(ctx)
    assert failed != retried
  end

  test "rolls back an unhealthy rollout to the exact previous healthy bytes after restart", ctx do
    {source1, evidence1, bytes1} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: good}} = release1} = publish(ctx, source1, "v1")
    assert {:ok, %{manifest_id: ^good, digest: digest} = known_good} = ReleaseWorkflow.promote(ctx.server, good, @web)

    {source2, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: bad}}} = publish(ctx, source2, "v2")
    update(ctx, &%{&1 | deploy_mode: :unhealthy})
    assert {:hold, :deployment_unhealthy} = ReleaseWorkflow.promote(ctx.server, bad, @web)

    prepare(ctx, 3)
    ctx = restart(ctx, tags: true)
    assert {:hold, :deployment_unhealthy} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    assert {:hold, :superseded_release} = ReleaseWorkflow.promote(ctx.server, good, @web)
    assert {:hold, :no_known_good_rollback} = rollback(ctx.server, good, bad, "3", @web)
    update(ctx, &put_in(&1.evidence[{@scope, source1}], nil))
    assert {:hold, :unverified_release_artifact} = rollback(ctx.server, bad, good, "2", @web)

    [first | _] = evidence1.receipts
    extra = %{first | key: "later-verification", artifacts: %{}}
    conflicting = %{extra | artifacts: %{@web => String.duplicate("f", 64)}}
    update(ctx, &put_in(&1.evidence[{@scope, source1}], %{evidence1 | receipts: [conflicting | evidence1.receipts]}))
    assert {:hold, :unverified_release_artifact} = rollback(ctx.server, bad, good, "2", @web)

    refreshed = %{evidence1 | receipts: [extra | evidence1.receipts]}
    update(ctx, &put_in(&1.evidence[{@scope, source1}], refreshed))
    update(ctx, &put_in(&1.archive[digest], "wrong rollback bytes"))
    assert {:hold, :artifact_unverified} = rollback(ctx.server, bad, good, "2", @web)
    assert [_, _] = deployments(ctx)

    update(ctx, fn state -> %{put_in(state.archive[digest], bytes1.web) | deploy_mode: :healthy} end)
    assert {:ok, ^known_good} = rollback(ctx.server, bad, good, "2", @web)
    ctx = restart(ctx)
    assert {:ok, ^known_good} = rollback(ctx.server, bad, good, "2", @web)
    update(ctx, &put_in(&1.evidence[{@scope, source1}], nil))
    assert {:hold, :unverified_release_artifact} = rollback(ctx.server, bad, good, "2", @web)
    assert {:hold, :superseded_release} = ReleaseWorkflow.promote(ctx.server, bad, @web)
    assert {:hold, :no_known_good_rollback} = rollback(ctx.server, good, bad, "3", @web)

    assert [_, _, {request, payload}] = deployments(ctx)
    assert %{operation: :rollback, artifact: ^known_good, release: ^release1} = request
    assert %{artifact: %{manifest_id: ^bad}, health: :unhealthy} = request.expected

    assert payload == bytes1.web
  end

  test "an unhealthy rollback retains the artifact observed healthy before it", ctx do
    {first, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id1}}} = publish(ctx, first, "v1")
    assert {:ok, %{manifest_id: ^id1}} = ReleaseWorkflow.promote(ctx.server, id1, @web)

    {second, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: id2}}} = publish(ctx, second, "v2")
    assert {:ok, %{manifest_id: ^id2} = good} = ReleaseWorkflow.promote(ctx.server, id2, @web)

    update(ctx, &%{&1 | deploy_mode: :unhealthy})
    assert {:hold, :deployment_unhealthy} = rollback(ctx.server, id2, id1, "2", @web)
    update(ctx, &%{&1 | deploy_mode: :healthy})
    assert {:ok, ^good} = rollback(restart(ctx).server, id1, id2, "3", @web)
    assert [_, _, {%{operation: :rollback}, _}, {%{operation: :rollback, artifact: ^good}, _}] = deployments(ctx)
  end

  test "a restored revision that later degrades retains the exact healthy recovery target", ctx do
    {first, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id1}}} = publish(ctx, first, "v1")
    assert {:ok, %{manifest_id: ^id1}} = ReleaseWorkflow.promote(ctx.server, id1, @web)

    {second, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: id2}}} = publish(ctx, second, "v2")
    assert {:ok, %{manifest_id: ^id2} = second_artifact} = ReleaseWorkflow.promote(ctx.server, id2, @web)

    {third, _, _} = prepare(ctx, 3)
    assert {:ok, %{manifest: %{id: id3}}} = publish(ctx, third, "v3")
    assert {:ok, %{manifest_id: ^id3} = third_artifact} = ReleaseWorkflow.promote(ctx.server, id3, @web)
    assert {:ok, ^second_artifact} = rollback(ctx.server, id3, id2, "3", @web)

    update(ctx, &put_in(&1.live["fixture/web"].health, :unhealthy))
    ctx = restart(ctx)
    assert {:hold, :deployment_unhealthy} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    assert {:hold, :no_known_good_rollback} = rollback(ctx.server, id2, id1, "4", @web)
    assert {:ok, ^third_artifact} = rollback(ctx.server, id2, id3, "4", @web)
    assert [_, _, _, {%{operation: :rollback}, _}, {recovery, _}] = deployments(ctx)
    assert %{operation: :rollback, artifact: ^third_artifact} = recovery
  end

  test "a lost rollback reply can be retried but cannot undo a later reversal at a different revision", ctx do
    {first, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: first_id}}} = publish(ctx, first, "v1")
    assert {:ok, first_artifact} = ReleaseWorkflow.promote(ctx.server, first_id, @web)
    {second, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: second_id}}} = publish(ctx, second, "v2")
    assert {:ok, second_artifact} = ReleaseWorkflow.promote(ctx.server, second_id, @web)

    assert {:ok, state} = ReleaseWorkflow.deployment_state(ctx.server, @web)
    assert %{active: ^second_artifact, previous_healthy: ^first_artifact, revision: revision, health: :healthy} = state
    assert {:hold, :invalid_rollback_request} = ReleaseWorkflow.rollback(ctx.server, @web, %{from: second_id})
    update(ctx, &%{&1 | deploy_mode: :lost_reply})
    assert {:ok, ^first_artifact} = rollback(ctx.server, second_id, first_id, revision, @web)
    ctx = restart(ctx)
    assert {:ok, ^first_artifact} = rollback(ctx.server, second_id, first_id, revision, @web)
    assert {:ok, %{revision: restored_revision}} = ReleaseWorkflow.deployment_state(ctx.server, @web)
    assert {:ok, ^second_artifact} = rollback(ctx.server, first_id, second_id, restored_revision, @web)

    assert {:hold, :no_known_good_rollback} = rollback(ctx.server, second_id, first_id, revision, @web)
    assert [_, _, {%{operation: :rollback}, _}, {%{operation: :rollback}, _}] = deployments(ctx)
  end

  test "rollback uses the previous deployment per component even when components skipped releases", ctx do
    ctx = restart(ctx, components: %{@web => policy(ctx.fixture, "fixture/web"), @docs => policy(ctx.fixture, "fixture/docs")})
    {source1, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: first}}} = publish(ctx, source1, "v1")
    assert {:ok, %{manifest_id: ^first} = first_docs} = ReleaseWorkflow.promote(ctx.server, first, @docs)

    {source2, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: second}}} = publish(ctx, source2, "v2")
    assert {:ok, %{manifest_id: ^second} = second_web} = ReleaseWorkflow.promote(ctx.server, second, @web)

    {source3, _, _} = prepare(ctx, 3)
    assert {:ok, %{manifest: %{id: third}}} = publish(ctx, source3, "v3")

    assert [{:ok, artifact}, {:ok, artifact}] =
             [@docs, @docs]
             |> Task.async_stream(&ReleaseWorkflow.promote(ctx.server, third, &1))
             |> Enum.map(fn {:ok, result} -> result end)

    assert {:ok, ^first_docs} = rollback(ctx.server, third, first, "2", @docs)
    assert {:ok, ^second_web} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    assert [_, _, {promotion, _}, {%{operation: :rollback}, _}] = deployments(ctx)
    assert %{operation: :promote, expected: %{scope: %{component: @docs}}} = promotion
  end

  test "holds on an unmanaged active artifact or a different configured destination", ctx do
    {source, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id}}} = publish(ctx, source, "v1")
    scope = Map.merge(@scope, %{component: @web, destination: "fixture/web"})

    unknown_artifact = %{manifest_id: id, digest: String.duplicate("a", 64)}
    foreign = %{scope: scope, revision: "17", artifact: unknown_artifact, health: :healthy}
    update(ctx, &put_in(&1.live[scope.destination], foreign))
    assert {:hold, :deployment_drift} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert deployments(ctx) == []

    update(ctx, &%{&1 | live: %{}})
    assert {:ok, %{manifest_id: ^id}} = ReleaseWorkflow.promote(ctx.server, id, @web)
    ctx = restart(ctx, components: %{@web => policy(ctx.fixture, "fixture/other")})
    assert {:hold, :deployment_destination_changed} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    assert {:hold, :deployment_destination_changed} = ReleaseWorkflow.promote(ctx.server, id, @web)
    assert [_] = deployments(ctx)
  end

  test "a foreign matching revision cannot settle a rejected deployment or replace recorded history", ctx do
    {first, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id1}}} = publish(ctx, first, "v1")
    assert {:ok, %{manifest_id: ^id1}} = ReleaseWorkflow.promote(ctx.server, id1, @web)

    {second, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: id2}}} = publish(ctx, second, "v2")
    update(ctx, &%{&1 | deploy_mode: :pending})
    assert {:hold, :deployment_unconfirmed} = ReleaseWorkflow.promote(ctx.server, id2, @web)
    assert [_, {request, _}] = deployments(ctx)
    destination = request.expected.scope.destination

    update(ctx, fn state ->
      state
      |> Fixture.apply_mode(request, :healthy)
      |> put_in([:attempts, request.attempt], :not_applied)
    end)

    assert {:hold, :deployment_drift} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    update(ctx, &put_in(&1.attempts[request.attempt], {:applied, "foreign-revision"}))
    assert {:hold, :deployment_drift} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)

    update(ctx, &Fixture.apply_mode(&1, request, :healthy))
    assert {:ok, %{manifest_id: ^id2}} = ReleaseWorkflow.reconcile_deployment(ctx.server, @web)
    update(ctx, &put_in(&1.live[destination].revision, "redeployed"))
    assert {:hold, :deployment_drift} = rollback(ctx.server, id2, id1, "2", @web)
    assert [_, _] = deployments(ctx)
  end

  test "explicit forward recovery can replace an unhealthy first deployment without making it a rollback target", ctx do
    {first, _, _} = prepare(ctx, 1)
    assert {:ok, %{manifest: %{id: id1}}} = publish(ctx, first, "v1")
    update(ctx, &%{&1 | deploy_mode: :unhealthy})
    assert {:hold, :deployment_unhealthy} = ReleaseWorkflow.promote(ctx.server, id1, @web)
    assert {:hold, :no_known_good_rollback} = rollback(ctx.server, id1, id1, "1", @web)

    {second, _, _} = prepare(ctx, 2)
    assert {:ok, %{manifest: %{id: id2}}} = publish(ctx, second, "v2")
    update(ctx, &%{&1 | deploy_mode: :healthy})
    assert {:ok, %{manifest_id: ^id2}} = ReleaseWorkflow.promote(ctx.server, id2, @web)
    assert {:hold, :no_known_good_rollback} = rollback(ctx.server, id2, id1, "2", @web)
    assert {:hold, :superseded_release} = ReleaseWorkflow.promote(ctx.server, id1, @web)
  end

  test "a workflow is opt-in and rejects invalid settings and a journal bound to another scope", ctx do
    stop_supervised!(ReleaseWorkflow)

    for opts <- [
          Keyword.delete(ctx.workflow, :read_evidence),
          Keyword.put(ctx.workflow, :journal, "relative"),
          Keyword.put(ctx.workflow, :components, []),
          Keyword.put(ctx.workflow, :components, %{@web => :deploy}),
          Keyword.put(ctx.workflow, :target, "other")
        ] do
      child = Supervisor.child_spec({ReleaseWorkflow, opts}, id: :invalid_workflow)
      assert {:error, {:release_workflow_unavailable, _}} = start_supervised(child)
    end

    assert :error = ReleaseWorkflow.lookup(String.duplicate("0", 64), "none", self())
  end

  defp prepare(ctx, index) do
    commit = String.duplicate(to_string(index), 40)
    tree = String.duplicate(<<index + ?a>>, 40)
    source = %{commit: commit, tree: tree}
    bytes = %{web: "validated web bytes #{index}", docs: "validated docs bytes #{index}"}
    digests = Map.new(bytes, fn {name, contents} -> {Atom.to_string(name), ValidationReuse.digest(contents)} end)

    receipt = %{repository: @repo, target: @target, source: source, outcome: :passed}

    receipts = [
      Map.merge(receipt, %{key: "web-#{index}", artifacts: Map.take(digests, [@web])}),
      Map.merge(receipt, %{key: "docs-#{index}", artifacts: digests})
    ]

    evidence = %{scope: @scope, source: source, tasks: [%{id: "TASK-#{index}", commits: [commit]}], receipts: receipts}
    archive = Map.new(bytes, fn {name, contents} -> {Map.fetch!(digests, Atom.to_string(name)), contents} end)

    update(ctx, fn state ->
      state
      |> Map.put(:head, source)
      |> put_in([:evidence, {@scope, source}], evidence)
      |> Map.update!(:archive, &Map.merge(&1, archive))
    end)

    {source, evidence, bytes}
  end

  defp publish(ctx, source, tag), do: ReleaseWorkflow.publish(ctx.server, Map.put(source, :tag, tag))

  defp rollback(server, from_id, to_id, revision, component) do
    ReleaseWorkflow.rollback(server, component, %{from: from_id, to: to_id, revision: revision})
  end

  defp policy(fixture, destination), do: %{destination: destination, adapter: {Fixture, fixture}}

  defp restart(ctx, opts \\ []) do
    stop_supervised!(ReleaseWorkflow)

    if Keyword.get(opts, :tags, false) do
      stop_supervised!(TaggedRelease)
      start_supervised!({TaggedRelease, ctx.tagged})
    end

    workflow = Keyword.merge(ctx.workflow, Keyword.take(opts, [:components]))
    %{ctx | server: start_supervised!({ReleaseWorkflow, workflow}), workflow: workflow}
  end

  defp update(ctx, fun), do: Agent.update(ctx.fixture, fun)
  defp events(ctx), do: Agent.get(ctx.fixture, & &1.events)
  defp deployments(ctx), do: for({:deploy, request, bytes} <- events(ctx), do: {request, bytes})
end
