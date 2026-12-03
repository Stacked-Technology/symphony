defmodule SymphonyElixir.GitHub.TaggedRelease do
  @moduledoc """
  Publish a protected, annotated Git tag and GitHub Release through a trusted adapter.

  Use a separate release identity, a trusted manifest lookup, and a private
  durable journal on the sole coordinator host. A three-argument manifest lookup
  receives the manifest ID, exact tag, and requesting process within the
  trusted runtime. Never accept the adapter, its scope, or the
  manifest lookup from a coding worker. No deployment or artifact upload is
  performed: the release body records exact artifact digests.

  A durable claim precedes each append-only operation. Never reissue a claimed
  write, even if its observation is absent after a restart. Read-only
  reconciliation cannot advance the journal or invoke a write. A later publish
  can advance to a different, not-yet-claimed stage only after verifying the
  previous stage exactly.
  """

  use GenServer

  alias SymphonyElixir.GitHub.BranchName
  alias SymphonyElixir.ReleaseManifest

  @journal __MODULE__

  @type request :: %{tag: String.t(), manifest_id: String.t(), commit: String.t(), tree: String.t()}
  @type plan :: %{
          repository: String.t(),
          target: String.t(),
          actor_id: pos_integer(),
          manifest_id: String.t(),
          commit: String.t(),
          tree: String.t(),
          tag: String.t(),
          annotation: String.t(),
          body: String.t()
        }
  @type result :: {:ok, %{tag_oid: String.t(), release_id: pos_integer()}} | {:hold, atom()}

  defmodule Provider do
    @moduledoc """
    Trusted bounded GitHub adapter. Use the configured actor and repository;
    disable redirect, caching, POST retries and automatic conflicting recovery.

    Observe the exact protected target HEAD, independently verify that it is
    the approved merged source, and read the actual Git tree, annotated tag
    object, protected tag ref, and all GitHub Releases matching the exact tag,
    including drafts. Report those tag and release observations even when the
    protected HEAD has advanced beyond the plan's source. Treat incomplete, ambiguous or unauthenticated
    responses as errors, not missing resources. The actor ID in the snapshot is
    the authenticated session actor, and each release reports its actual author.

    The freeze must protect source, intended tag and release identity against
    every other writer until any dispatched write can no longer take effect.
    A read recheck or local mutex alone is not a sufficient guarantee. If it
    cannot be established, do not run the callback. Run it once, synchronously
    on the calling process. Both creates are append-only: no updates, deletes,
    implicit lightweight tag creation or replace operations. Creating a tag may
    internally create one annotated object and one protected ref, each at most
    once. Never report completion on provider write responses alone.
    """

    alias SymphonyElixir.GitHub.TaggedRelease

    @type snapshot :: %{
            repository: String.t(),
            target: String.t(),
            actor_id: pos_integer(),
            protected: true,
            merged: true,
            commit: String.t(),
            tree: String.t(),
            tag: :missing | map(),
            releases: [map()]
          }

    @callback observe(term(), TaggedRelease.plan()) :: {:ok, snapshot()} | {:error, term()}
    @callback create_tag(term(), TaggedRelease.plan()) :: term()
    @callback create_release(term(), TaggedRelease.plan(), String.t()) :: term()
    @callback with_frozen_scope(term(), TaggedRelease.plan(), (-> TaggedRelease.result())) :: TaggedRelease.result()
  end

  @doc "Start the sole coordinator journal in an explicitly configured trusted runtime."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Publish missing, never-claimed stages for the exact authorized release."
  @spec publish(GenServer.server(), request()) :: result()
  def publish(server, request), do: publish(server, request, 5_000)

  @doc "Publish with an explicit call timeout. Provider operations must remain bounded."
  @spec publish(GenServer.server(), request(), timeout()) :: result()
  def publish(server, request, timeout), do: GenServer.call(server, {:publish, request}, timeout)

  @doc "Verify a previous publication without writing to GitHub or the journal."
  @spec reconcile(GenServer.server(), request()) :: result()
  def reconcile(server, request), do: GenServer.call(server, {:reconcile, request})

  @doc "Read back a durably confirmed tag and release after the protected head may have advanced."
  @spec reconcile_published(GenServer.server(), request()) :: result()
  def reconcile_published(server, request), do: GenServer.call(server, {:reconcile_published, request}, :infinity)

  @doc "Check whether the publisher journal has ever claimed a write under the exact tag."
  @spec unclaimed?(GenServer.server(), ReleaseManifest.scope(), String.t()) :: boolean()
  def unclaimed?(server, scope, tag), do: GenServer.call(server, {:unclaimed, scope, tag}, :infinity)

  @impl GenServer
  def init(opts) do
    settings = Map.new(opts)

    with %{repository: repo, target: target, actor_id: actor, manifest_lookup: lookup} <- settings,
         %{provider: {provider, _}, journal: path} <- settings,
         true <- repository?(repo) and BranchName.valid?(target) and is_integer(actor) and actor > 0,
         true <- (is_function(lookup, 1) or is_function(lookup, 3)) and provider?(provider),
         true <- is_binary(path) and String.valid?(path) and Path.type(path) == :absolute,
         {:ok, @journal} <- :dets.open_file(@journal, file: String.to_charlist(path), type: :set, repair: false) do
      {:ok, settings}
    else
      _ -> {:stop, :tagged_release_unavailable}
    end
  end

  @impl GenServer
  def handle_call({:unclaimed, scope, tag}, _from, state) do
    unclaimed? =
      Map.take(state, [:repository, :target]) == scope and tag?(tag) and
        :dets.lookup(@journal, journal_key(%{repository: state.repository, tag: tag})) == []

    {:reply, unclaimed?, state}
  end

  def handle_call({operation, request}, {caller, _}, state) do
    result =
      safely(fn ->
        with {:ok, plan} <- plan(state, request, caller) do
          run(operation, state, plan)
        end
      end)

    {:reply, result, state}
  end

  defp plan(state, %{tag: tag, manifest_id: id, commit: commit, tree: tree} = request, caller)
       when map_size(request) == 4 do
    %{repository: repo, target: target, actor_id: actor, manifest_lookup: lookup} = state

    with true <- tag?(tag) and hash?(id, 64) and hash?(commit, 40) and hash?(tree, 40),
         {:ok, %{id: ^id} = raw} <- lookup_manifest(lookup, id, tag, caller),
         {:ok, %{id: ^id, repository: ^repo, target: ^target, source: %{commit: ^commit, tree: ^tree}} = manifest} <-
           ReleaseManifest.build(raw) do
      annotation = "Symphony release manifest #{id}\n"
      body = release_body(manifest)

      {:ok,
       %{
         repository: repo,
         target: target,
         actor_id: actor,
         manifest_id: id,
         commit: commit,
         tree: tree,
         tag: tag,
         annotation: annotation,
         body: body
       }}
    else
      _ -> {:hold, :unverified_manifest}
    end
  end

  defp plan(_, _, _), do: {:hold, :unverified_manifest}

  defp lookup_manifest(lookup, id, tag, caller) when is_function(lookup, 3), do: lookup.(id, tag, caller)
  defp lookup_manifest(lookup, id, _tag, _caller), do: lookup.(id)

  defp release_body(manifest) do
    %{id: id, source: %{commit: commit, tree: tree}, artifacts: artifacts} = manifest
    digests = Enum.map_join(Enum.sort(artifacts), "", fn {name, digest} -> "- `#{name}`: `#{digest}`\n" end)
    "Manifest: `#{id}`\nSource: `#{commit}`\nTree: `#{tree}`\n\nArtifacts (SHA-256):\n" <> digests
  end

  defp run(:reconcile, %{provider: provider}, plan) do
    with {:ok, release} <- observe(provider, plan),
         {:ok, journal} <- journal(plan) do
      confirmed(plan, release, journal)
    end
  end

  defp run(:reconcile_published, %{provider: provider}, plan) do
    with {:ok, {:confirmed, _, _} = stage} <- journal(plan),
         {:ok, observation} <- observe(provider, plan, :published) do
      confirmed(plan, observation, stage)
    else
      {:ok, _stage} -> {:hold, :not_published}
      {:hold, _} = hold -> hold
    end
  end

  defp run(:publish, %{provider: {module, ctx} = provider}, plan) do
    result =
      module.with_frozen_scope(ctx, plan, fn ->
        with {:ok, observation} <- observe(provider, plan),
             {:ok, journal} <- journal(plan) do
          advance(provider, plan, observation, journal)
        end
      end)

    verify_publish_result(result, plan)
  end

  defp verify_publish_result({:ok, %{tag_oid: oid, release_id: id}}, plan) do
    case journal(plan) do
      {:ok, {:confirmed, ^oid, ^id}} -> {:ok, %{tag_oid: oid, release_id: id}}
      _ -> {:hold, :publication_unavailable}
    end
  end

  defp verify_publish_result({:hold, reason} = hold, _plan) when is_atom(reason), do: hold
  defp verify_publish_result(_result, _plan), do: {:hold, :publication_unavailable}

  defp advance({module, ctx} = provider, plan, %{tag: :missing, releases: []}, :unclaimed) do
    record!(plan, :tag_claimed)
    module.create_tag(ctx, plan)

    with {:ok, observation} <- observe(provider, plan) do
      advance(provider, plan, observation, :tag_claimed)
    end
  end

  defp advance({module, ctx} = provider, plan, %{tag: tag, releases: []}, :tag_claimed) when tag != :missing do
    with {:ok, oid} <- verify_tag(plan, tag) do
      record!(plan, {:release_claimed, oid})
      module.create_release(ctx, plan, oid)

      with {:ok, observation} <- observe(provider, plan) do
        confirm_publication(plan, observation, {:release_claimed, oid})
      end
    end
  end

  defp advance(_provider, plan, observation, journal), do: confirm_publication(plan, observation, journal)

  defp confirm_publication(plan, observation, {:release_claimed, _} = stage) do
    with {:ok, %{tag_oid: oid, release_id: id} = receipt} <- confirmed(plan, observation, stage) do
      record!(plan, {:confirmed, oid, id})
      {:ok, receipt}
    end
  end

  defp confirm_publication(plan, observation, stage), do: confirmed(plan, observation, stage)

  defp confirmed(plan, observation, {:confirmed, oid, id}) do
    case confirmed(plan, observation, {:release_claimed, oid}) do
      {:ok, %{release_id: ^id}} = confirmed -> confirmed
      _ -> {:hold, :conflicting_release}
    end
  end

  defp confirmed(plan, %{tag: tag, releases: [release]}, {:release_claimed, expected_oid}) do
    with {:ok, ^expected_oid} <- verify_tag(plan, tag),
         {:ok, release_id} <- verify_release(plan, release) do
      {:ok, %{tag_oid: expected_oid, release_id: release_id}}
    else
      _ -> {:hold, :conflicting_release}
    end
  end

  defp confirmed(_plan, %{tag: :missing, releases: []}, :unclaimed), do: {:hold, :not_published}
  defp confirmed(_plan, %{releases: []}, :unclaimed), do: {:hold, :conflicting_release}
  defp confirmed(_plan, %{releases: []}, _journal), do: {:hold, :reconcile_required}
  defp confirmed(_plan, _observation, _journal), do: {:hold, :conflicting_release}

  defp observe({module, ctx}, %{repository: repo, target: target, actor_id: actor} = plan, mode \\ :current) do
    case module.observe(ctx, plan) do
      {:ok, %{repository: ^repo, target: ^target, actor_id: ^actor, protected: true, merged: true} = snapshot} ->
        observed_snapshot(snapshot, plan, mode)

      _ ->
        {:hold, :unverified_source}
    end
  end

  defp observed_snapshot(%{commit: commit, tree: tree, tag: tag, releases: releases}, plan, mode)
       when (tag == :missing or is_map(tag)) and is_integer(length(releases)) do
    if observed_source?(mode, plan, commit, tree) do
      {:ok, %{tag: tag, releases: releases}}
    else
      {:hold, :stale_or_incomplete_source}
    end
  end

  defp observed_snapshot(_snapshot, _plan, _mode), do: {:hold, :stale_or_incomplete_source}

  defp observed_source?(:published, _plan, commit, tree), do: hash?(commit, 40) and hash?(tree, 40)

  defp observed_source?(:current, %{commit: commit, tree: tree}, observed_commit, observed_tree) do
    commit == observed_commit and tree == observed_tree
  end

  defp verify_tag(%{tag: tag, commit: commit, annotation: annotation}, observed) do
    expected = %{
      name: tag,
      protected: true,
      type: :annotated,
      object_type: :commit,
      object: commit,
      message: annotation
    }

    with %{oid: oid} <- observed,
         true <- Map.take(observed, Map.keys(expected)) == expected,
         true <- hash?(oid, 40) and oid != commit do
      {:ok, oid}
    else
      _ -> {:hold, :conflicting_tag}
    end
  end

  defp verify_release(%{tag: tag, actor_id: actor, body: body}, observed) do
    case observed do
      %{tag: ^tag, name: ^tag, actor_id: ^actor, body: ^body, draft: false, prerelease: false, id: id}
      when is_integer(id) and id > 0 ->
        {:ok, id}

      _ ->
        {:hold, :conflicting_release}
    end
  end

  defp journal(plan) do
    key = journal_key(plan)
    intent = fingerprint(plan)

    case :dets.lookup(@journal, key) do
      [] ->
        {:ok, :unclaimed}

      [{^key, {1, ^intent, :tag_claimed}}] ->
        {:ok, :tag_claimed}

      [{^key, {1, ^intent, {:release_claimed, oid} = stage}}] ->
        read_release_stage(oid, stage)

      [{^key, {1, ^intent, {:confirmed, oid, id} = stage}}] when is_integer(id) and id > 0 ->
        read_release_stage(oid, stage)

      _ ->
        {:hold, :journal_conflict}
    end
  end

  defp read_release_stage(oid, stage) do
    if hash?(oid, 40), do: {:ok, stage}, else: {:hold, :journal_conflict}
  end

  defp record!(plan, stage) do
    :ok = :dets.insert(@journal, {journal_key(plan), {1, fingerprint(plan), stage}})
    :ok = :dets.sync(@journal)
  end

  defp journal_key(plan), do: {String.downcase(plan.repository), plan.tag}

  defp fingerprint(plan) do
    :crypto.hash(:sha256, :erlang.term_to_binary({:symphony_tagged_release_v1, plan}, [:deterministic]))
  end

  defp safely(fun) do
    fun.()
  rescue
    _ -> {:hold, :publication_unavailable}
  catch
    :exit, _ -> {:hold, :publication_unavailable}
  end

  defp provider?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?([observe: 2, create_tag: 2, create_release: 3, with_frozen_scope: 3], fn {name, arity} ->
        function_exported?(module, name, arity)
      end)
  end

  defp repository?(repo), do: is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/, repo)

  defp tag?(tag) do
    BranchName.valid?(tag) and not String.starts_with?(tag, "refs/")
  end

  defp hash?(value, size) do
    is_binary(value) and byte_size(value) == size and Regex.match?(~r/\A[0-9a-f]+\z/, value)
  end
end
