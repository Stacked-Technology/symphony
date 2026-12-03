defmodule SymphonyElixir.ReleaseWorkflow do
  @moduledoc """
  Assemble and publish an attested release, then explicitly promote or roll back
  one component using its archived artifact.

  Start one workflow in the trusted release runtime with an operator-owned
  journal. Supply the evidence reader and per-component deployment adapters from
  trusted configuration. The normal Symphony supervision tree does not start it.
  """

  use GenServer

  alias SymphonyElixir.GitHub.{BranchName, TaggedRelease}
  alias SymphonyElixir.{ReleaseManifest, ValidationReuse}

  @journal __MODULE__
  @timeout 30_000
  @empty_position %{active: nil, revision: nil, previous: nil, last_rollback: nil, sequence: 0, pending: nil}

  @type source :: %{commit: String.t(), tree: String.t()}
  @type receipt :: %{
          repository: String.t(),
          target: String.t(),
          source: source(),
          key: String.t(),
          outcome: :passed,
          artifacts: %{String.t() => ReleaseManifest.digest()}
        }
  @type evidence :: %{scope: ReleaseManifest.scope(), source: source(), tasks: [ReleaseManifest.task()], receipts: [receipt()]}
  @type release :: %{
          manifest: ReleaseManifest.manifest(),
          tag: String.t(),
          publication: %{tag_oid: String.t(), release_id: pos_integer()}
        }
  @type hold :: {:hold, atom()}
  @type artifact :: %{manifest_id: ReleaseManifest.digest(), digest: ReleaseManifest.digest()}
  @type deployment_state :: %{
          active: artifact() | nil,
          previous_healthy: artifact() | nil,
          revision: String.t(),
          health: :empty | :healthy | :unhealthy
        }
  @type rollback_request :: %{
          from: ReleaseManifest.digest(),
          to: ReleaseManifest.digest(),
          revision: String.t()
        }

  defmodule Deployment do
    @moduledoc """
    Trusted, bounded hooks for a single configured destination.

    Fetch authentic archive bytes by digest and deploy those exact bytes. Bind
    write acceptance to the expected scope, revision, active artifact,
    and health. The revision changes on every deployment transition.
    Respect the destination's own authorization controls and fence duplicate
    writes by attempt ID.

    Observe the actual running artifact and its health. For a non-nil attempt
    ID, return a settled observation only when that claim can no longer take
    effect. Report `:not_applied` for a claim that completed without effect, or
    `{:applied, revision}` with the revision created by this specific attempt.
    Without an attempt ID, report `:current` with the live revision and health.
    Observation never dispatches a deploy.
    """

    alias SymphonyElixir.ReleaseWorkflow

    @type scope :: %{
            repository: String.t(),
            target: String.t(),
            component: String.t(),
            destination: String.t()
          }
    @type observation :: %{
            scope: scope(),
            attempt: String.t() | nil,
            revision: String.t(),
            outcome: :current | :not_applied | {:applied, String.t()},
            artifact: ReleaseWorkflow.artifact() | nil,
            health: :empty | :healthy | :unhealthy
          }
    @type request :: %{
            operation: :promote | :rollback,
            expected: observation(),
            attempt: String.t(),
            artifact: ReleaseWorkflow.artifact(),
            release: ReleaseWorkflow.release()
          }

    @callback fetch(term(), scope(), String.t()) :: {:ok, binary()} | {:error, term()}
    @callback observe(term(), scope(), String.t() | nil) :: {:ok, observation()} | {:error, term()}
    @callback deploy(term(), request(), binary()) :: term()
  end

  @doc "Start the sole workflow for an explicitly configured trusted runtime."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Authorize the exact tagged manifest on a request from the workflow process."
  @spec lookup(String.t(), String.t(), pid()) :: {:ok, ReleaseManifest.manifest()} | :error
  def lookup(id, tag, caller) do
    with true <- is_pid(caller) and Process.whereis(__MODULE__) == caller,
         ^id <- load({:tag, tag}),
         %{manifest: %{id: ^id} = manifest, tag: ^tag} <- load({:release, id}) do
      {:ok, manifest}
    else
      _ -> :error
    end
  end

  @doc "Publish the exact tagged release using scoped evidence from the configured reader."
  @spec publish(GenServer.server(), %{tag: String.t(), commit: String.t(), tree: String.t()}) :: {:ok, release()} | hold()
  def publish(server, source), do: GenServer.call(server, {:publish, source}, @timeout)

  @doc "Promote a published release's artifact for an explicitly deployable component."
  @spec promote(GenServer.server(), ReleaseManifest.digest(), String.t()) :: {:ok, artifact()} | hold()
  def promote(server, id, component), do: GenServer.call(server, {:deployment, component, {:promote, id}}, @timeout)

  @doc "Read a settled deployment and its previous healthy artifact without dispatching a deploy."
  @spec deployment_state(GenServer.server(), String.t()) :: {:ok, deployment_state()} | hold()
  def deployment_state(server, component), do: GenServer.call(server, {:deployment, component, :state}, @timeout)

  @doc "Restore the exact previous healthy release from the specified active revision."
  @spec rollback(GenServer.server(), String.t(), rollback_request()) :: {:ok, artifact()} | hold()
  def rollback(server, component, %{from: from_id, to: to_id, revision: revision})
      when is_binary(from_id) and is_binary(to_id) and is_binary(revision) and byte_size(revision) > 0 do
    GenServer.call(server, {:deployment, component, {:rollback, from_id, to_id, revision}}, @timeout)
  end

  def rollback(_server, _component, _request), do: {:hold, :invalid_rollback_request}

  @doc "Check the settled deployment and persist verified observations without dispatching a deploy."
  @spec reconcile_deployment(GenServer.server(), String.t()) :: {:ok, artifact()} | hold()
  def reconcile_deployment(server, component), do: GenServer.call(server, {:deployment, component, :reconcile}, @timeout)

  @impl GenServer
  def init(opts) do
    components = Keyword.get(opts, :components, %{})

    with {:ok, repository} <- Keyword.fetch(opts, :repository),
         {:ok, target} <- Keyword.fetch(opts, :target),
         {:ok, read_evidence} when is_function(read_evidence, 2) <- Keyword.fetch(opts, :read_evidence),
         {:ok, path} <- Keyword.fetch(opts, :journal),
         true <- repository?(repository) and BranchName.valid?(target) and valid_path?(path) and components?(components),
         {:ok, @journal} <- :dets.open_file(@journal, file: String.to_charlist(path), type: :set, repair: false),
         scope = %{repository: repository, target: target},
         :ok <- bind_scope(scope) do
      {:ok, %{scope: scope, read_evidence: read_evidence, components: components}}
    else
      _ -> {:stop, :release_workflow_unavailable}
    end
  end

  @impl GenServer
  def handle_call({:publish, request}, _from, state), do: {:reply, publish_release(state, request), state}

  def handle_call({:deployment, component, operation}, _from, state) do
    result =
      with {:ok, scope, adapter} <- deployment_scope(state, component),
           {:ok, position} <- position(scope),
           {:ok, position, observation} <- observe(scope, adapter, position) do
        transition(state, adapter, operation, position, observation)
      end

    {:reply, result, state}
  end

  @impl GenServer
  def format_status(status), do: Map.drop(status, [:state, :message, :log])

  defp publish_release(state, %{tag: tag, commit: commit, tree: tree} = request) when map_size(request) == 3 do
    source = %{commit: commit, tree: tree}

    with true <- BranchName.valid?(tag) and not String.starts_with?(tag, "refs/") and hash?(commit, 40) and hash?(tree, 40),
         {:ok, manifest} <- release_manifest(state, source, tag),
         {:ok, record} <- stage_release(state.scope, manifest, tag) do
      result = publish_tagged(record, Map.put(request, :manifest_id, manifest.id))
      confirm_release(record, result)
    else
      false -> {:hold, :invalid_release_request}
      {:hold, _} = hold -> hold
    end
  end

  defp publish_release(_state, _request), do: {:hold, :invalid_release_request}

  defp publish_tagged(%{publication: nil}, request) do
    call(fn -> TaggedRelease.publish(TaggedRelease, request, :infinity) end)
  end

  defp publish_tagged(_record, request) do
    call(fn -> TaggedRelease.reconcile_published(TaggedRelease, request) end)
  end

  defp release_manifest(state, source, tag) do
    case load({:release, load({:tag, tag})}) do
      %{manifest: %{source: ^source, validations: keys} = manifest, publication: publication} ->
        case assemble(state, source, keys) do
          {:ok, ^manifest} = result -> result
          _ when is_nil(publication) -> assemble(state, source, :all)
          _ -> {:hold, :unverified_release_evidence}
        end

      _ ->
        assemble(state, source, :all)
    end
  end

  defp assemble(%{scope: %{repository: repo, target: target} = scope, read_evidence: reader}, source, required) do
    evidence = call(fn -> reader.(scope, source) end)

    with {:ok, %{scope: ^scope, source: ^source, tasks: tasks, receipts: receipts}}
         when is_integer(length(receipts)) <- evidence,
         {:ok, _, _} = full <- collect_receipts(receipts, repo, target, source),
         {:ok, keys, artifacts} <- select_receipts(full, receipts, required, scope, source),
         record = %{source: source, tasks: tasks, validations: keys, artifacts: artifacts, previous: nil},
         {:ok, _manifest} = result <- ReleaseManifest.build(Map.merge(scope, record)) do
      result
    else
      _ -> {:hold, :unverified_release_evidence}
    end
  end

  defp select_receipts(full, _receipts, :all, _scope, _source), do: full

  defp select_receipts(_full, receipts, keys, %{repository: repo, target: target}, source) do
    selected = for %{key: key} = receipt <- receipts, key in keys, do: receipt
    collect_receipts(selected, repo, target, source)
  end

  defp collect_receipts(receipts, repo, target, source) do
    Enum.reduce_while(receipts, {:ok, [], %{}}, fn
      %{
        repository: ^repo,
        target: ^target,
        source: ^source,
        key: key,
        outcome: :passed,
        artifacts: artifacts
      },
      {:ok, keys, all}
      when is_map(artifacts) ->
        if Map.take(artifacts, Map.keys(all)) == Map.take(all, Map.keys(artifacts)) do
          {:cont, {:ok, [key | keys], Map.merge(all, artifacts)}}
        else
          {:halt, :error}
        end

      _, _acc ->
        {:halt, :error}
    end)
  end

  defp stage_release(scope, %{id: id} = manifest, tag) do
    case {load({:tag, tag}), load({:release, id})} do
      {^id, %{manifest: ^manifest, tag: ^tag} = record} ->
        {:ok, record}

      {prior_id, existing} ->
        with {:ok, tag_reservations} <- tag_reservation(tag, prior_id),
             {:ok, manifest_reservations} <- manifest_reservation(existing),
             {:ok, retired} <- unclaimed_reservations(scope, tag_reservations ++ manifest_reservations) do
          record_stage(manifest, tag, retired)
        else
          _ -> {:hold, :release_conflict}
        end
    end
  end

  defp tag_reservation(_tag, nil), do: {:ok, []}

  defp tag_reservation(tag, id) do
    case load({:release, id}) do
      %{publication: nil, tag: ^tag} -> {:ok, [{tag, {:release, id}}]}
      _ -> :error
    end
  end

  defp manifest_reservation(nil), do: {:ok, []}

  defp manifest_reservation(%{publication: nil, tag: tag, manifest: %{id: id}}) do
    if load({:tag, tag}) == id, do: {:ok, [{tag, {:tag, tag}}]}, else: :error
  end

  defp manifest_reservation(_record), do: :error

  defp unclaimed_reservations(scope, reservations) do
    if Enum.all?(reservations, fn {tag, _} -> unclaimed?(scope, tag) end) do
      {:ok, Enum.map(reservations, fn {_, key} -> {key, nil} end)}
    else
      :error
    end
  end

  defp unclaimed?(scope, tag), do: call(fn -> TaggedRelease.unclaimed?(TaggedRelease, scope, tag) end) == true

  defp record_stage(manifest, tag, retired) do
    record = %{manifest: manifest, tag: tag, publication: nil, sequence: nil, conflicted: false}
    record!([{{:tag, tag}, manifest.id}, {{:release, manifest.id}, record} | retired])
    {:ok, record}
  end

  defp confirm_release(%{publication: nil} = record, {:ok, receipt}) do
    sequence = (load(:sequence) || 0) + 1
    record!(:sequence, sequence)

    confirmed = %{record | publication: receipt, sequence: sequence}
    record!({:release, record.manifest.id}, confirmed)
    {:ok, public_release(confirmed)}
  end

  defp confirm_release(%{publication: receipt} = record, {:ok, receipt}) do
    if record.conflicted, do: record!({:release, record.manifest.id}, %{record | conflicted: false})
    {:ok, public_release(record)}
  end

  defp confirm_release(record, {:ok, _different}), do: publication_conflict(record, {:hold, :conflicting_release})

  defp confirm_release(record, {:hold, reason} = hold)
       when reason in [:conflicting_tag, :conflicting_release, :not_published, :journal_conflict],
       do: publication_conflict(record, hold)

  defp confirm_release(_record, {:hold, _} = hold), do: hold
  defp confirm_release(_record, :unavailable), do: {:hold, :publication_unavailable}

  defp publication_conflict(%{publication: %{}, conflicted: false} = record, hold) do
    record!({:release, record.manifest.id}, %{record | conflicted: true})
    hold
  end

  defp publication_conflict(_record, hold), do: hold

  defp public_release(record), do: Map.take(record, [:manifest, :tag, :publication])

  defp deployment_scope(state, component) do
    case Map.get(state.components, component) do
      %{destination: destination, adapter: adapter} ->
        {:ok, Map.merge(state.scope, %{component: component, destination: destination}), adapter}

      _ ->
        {:hold, :component_record_only}
    end
  end

  defp position(%{component: component, destination: destination}) do
    case load({:deployment, component}) do
      nil -> {:ok, Map.put(@empty_position, :destination, destination)}
      %{destination: ^destination} = position -> {:ok, position}
      _ -> {:hold, :deployment_destination_changed}
    end
  end

  defp observe(scope, {module, context}, position) do
    attempt = position.pending && position.pending.attempt

    case call(fn -> module.observe(context, scope, attempt) end) do
      {:ok, %{scope: ^scope, attempt: ^attempt, artifact: artifact, health: health, revision: revision} = observation}
      when is_binary(revision) and byte_size(revision) > 0 and
             ((is_nil(artifact) and health == :empty) or (is_map(artifact) and health in [:healthy, :unhealthy])) ->
        settle(position, observation)

      _ ->
        {:hold, :deployment_unconfirmed}
    end
  end

  defp settle(
         %{pending: nil, active: artifact, revision: current} = position,
         %{artifact: artifact, revision: revision, outcome: :current} = observation
       )
       when is_nil(current) or revision == current do
    {:ok, %{position | revision: revision}, observation}
  end

  defp settle(
         %{pending: %{artifact: artifact, expected: %{revision: before}}} = position,
         %{artifact: artifact, revision: revision, outcome: {:applied, revision}} = observation
       )
       when revision != before do
    current = %{advance_position(position) | revision: revision}
    record!({:deployment, observation.scope.component}, current)
    {:ok, current, observation}
  end

  defp settle(
         %{pending: %{expected: %{artifact: artifact, revision: revision}}} = position,
         %{artifact: artifact, revision: revision, scope: scope, outcome: :not_applied}
       ) do
    record!({:deployment, scope.component}, %{position | pending: nil})
    {:hold, :deployment_not_applied}
  end

  defp settle(_position, _observation), do: {:hold, :deployment_drift}

  defp advance_position(%{pending: %{operation: :promote} = pending} = position) do
    previous = if pending.expected.health == :healthy, do: position.active, else: position.previous

    %{
      position
      | active: pending.artifact,
        previous: previous,
        last_rollback: nil,
        sequence: pending.sequence,
        pending: nil
    }
  end

  defp advance_position(%{pending: %{operation: :rollback} = pending} = position) do
    previous = if pending.expected.health == :healthy, do: position.active

    last_rollback = %{artifact: position.active, revision: pending.expected.revision}
    %{position | active: pending.artifact, previous: previous, last_rollback: last_rollback, pending: nil}
  end

  defp transition(_state, _adapter, :reconcile, _position, observation), do: observed_result(observation)

  defp transition(_state, _adapter, :state, position, observation) do
    {:ok, %{active: position.active, previous_healthy: position.previous, revision: observation.revision, health: observation.health}}
  end

  defp transition(state, adapter, {:promote, id}, position, observation) do
    with {:ok, record, artifact} <- verified_artifact(state, id, observation.scope.component) do
      cond do
        position.active == artifact -> observed_result(observation)
        record.sequence <= position.sequence -> {:hold, :superseded_release}
        true -> deploy(adapter, :promote, position, observation, record, artifact)
      end
    end
  end

  defp transition(state, adapter, {:rollback, from_id, to_id, revision}, position, observation) do
    case position do
      %{
        last_rollback: %{artifact: %{manifest_id: ^from_id}, revision: ^revision},
        active: %{manifest_id: ^to_id} = restored
      } ->
        case verified_artifact(state, to_id, observation.scope.component) do
          {:ok, _, ^restored} -> observed_result(observation)
          _ -> {:hold, :unverified_release_artifact}
        end

      %{revision: ^revision, active: %{manifest_id: ^from_id}, previous: %{manifest_id: ^to_id} = previous} ->
        case verified_artifact(state, to_id, observation.scope.component) do
          {:ok, record, ^previous} -> deploy(adapter, :rollback, position, observation, record, previous)
          _ -> {:hold, :unverified_release_artifact}
        end

      _ ->
        {:hold, :no_known_good_rollback}
    end
  end

  defp verified_artifact(state, id, component) do
    stored = load({:release, id})

    with %{manifest: %{id: ^id, source: source} = manifest, publication: %{}, conflicted: false} = record <- stored,
         {:ok, digest} <- Map.fetch(manifest.artifacts, component),
         {:ok, ^manifest} <- assemble(state, source, manifest.validations) do
      {:ok, record, %{manifest_id: id, digest: digest}}
    else
      _ -> {:hold, :unverified_release_artifact}
    end
  end

  defp deploy({module, context} = adapter, operation, position, observation, record, %{digest: digest} = artifact) do
    scope = observation.scope

    with {:ok, bytes} when is_binary(bytes) <- call(fn -> module.fetch(context, scope, digest) end),
         ^digest <- ValidationReuse.digest(bytes) do
      attempt = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      request = %{
        operation: operation,
        expected: observation,
        attempt: attempt,
        artifact: artifact,
        release: public_release(record)
      }

      pending = Map.take(request, [:operation, :expected, :attempt, :artifact]) |> Map.put(:sequence, record.sequence)
      claimed = %{position | pending: pending}
      record!({:deployment, scope.component}, claimed)
      call(fn -> module.deploy(context, request, bytes) end)

      with {:ok, _position, verified} <- observe(scope, adapter, claimed), do: observed_result(verified)
    else
      _ -> {:hold, :artifact_unverified}
    end
  end

  defp observed_result(%{health: :healthy, artifact: artifact}), do: {:ok, artifact}
  defp observed_result(%{health: :unhealthy}), do: {:hold, :deployment_unhealthy}
  defp observed_result(%{health: :empty}), do: {:hold, :no_deployment}

  defp bind_scope(scope) do
    case load(:scope) do
      nil -> record!(:scope, scope)
      ^scope -> :ok
      _ -> :error
    end
  end

  defp load(key) do
    case :dets.lookup(@journal, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  defp record!(key, value), do: record!([{key, value}])

  defp record!(rows) do
    :ok = :dets.insert(@journal, rows)
    :ok = :dets.sync(@journal)
  end

  defp call(fun) do
    fun.()
  catch
    _, _ -> :unavailable
  end

  defp components?(components) when is_map(components) do
    Enum.all?(components, fn {name, policy} ->
      is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,159}\z/, name) and valid_policy?(policy)
    end)
  end

  defp components?(_), do: false

  defp valid_policy?(:record_only), do: true

  defp valid_policy?(%{destination: destination, adapter: {module, _context}}) do
    is_binary(destination) and byte_size(destination) > 0 and String.valid?(destination) and is_atom(module) and
      Code.ensure_loaded?(module) and
      Enum.all?([fetch: 3, observe: 3, deploy: 3], fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  defp valid_policy?(_), do: false

  defp valid_path?(path), do: is_binary(path) and String.valid?(path) and Path.type(path) == :absolute
  defp repository?(repo), do: is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/, repo)

  defp hash?(value, size) do
    is_binary(value) and byte_size(value) == size and Regex.match?(~r/\A[0-9a-f]+\z/, value)
  end
end
