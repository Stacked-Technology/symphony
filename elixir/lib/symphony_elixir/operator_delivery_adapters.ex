defmodule SymphonyElixir.OperatorDeliveryAdapters do
  @moduledoc """
  Trusted local callback binding for DeliveryCycle.

  The configured operator-owned checkout holds the Git objects. Publication
  calls the real immutable-ref/draft adapter only after the durable claim.
  Reconciliation is read-only: it asks the guarded launcher for the existing
  PR number and independently observes the exact GitHub draft. It never
  calls publication. The operator launcher must make its reconciliation
  operation read-only, retain candidates, and durably serialize claims.

  A publication receipt is only an exact pending PR, not review, merge,
  completion or deployment. User-supplied candidate code never configures
  the operator checkout, executable, or launcher.
  """

  alias SymphonyElixir.{
    BatchCandidate,
    ChangesetInventory,
    ChangesetStore,
    DeliveryCycle,
    IntegrationWindow,
    ManagedValidation,
    TrustedAdapterCommand,
    ValidationReuse
  }

  import SymphonyElixir.TrustedAdapterCommand, only: [is_launcher_refusal: 1]

  alias SymphonyElixir.GitHub.{BranchName, OperatorBatchRead, OperatorPublication}

  @operations ~w(delivery_load delivery_validate delivery_failure delivery_claim delivery_reconcile delivery_finish)
  @projection_operation "delivery_load_speculative"
  @type command :: (map(), String.t(), map() -> TrustedAdapterCommand.diagnostic_result())
  @type result :: {:ok, DeliveryCycle.adapters()} | {:error, :invalid_delivery_adapter_settings}

  @doc """
  Build callbacks using fixed operator GitHub settings, absolute `:checkout`,
  `:identity` (BatchCandidate identity), `:publication` (long-lived
  OperatorPublication PID), and the guarded local command plan. The optional
  `:prepare_timeout_ms` defaults to 15 seconds.

  External launcher validation is the default. To opt in, supply
  `:managed_validation` as `%{settings: managed, job: builder}` in private
  operator settings, never in a workflow or worker payload. The trusted
  builder takes the exact delivery scope and candidate and returns
  `{:ok, job}`, with complete changed paths from the checked Git objects
  (both rename paths), an exact validation input and a unique execution owner.
  It may stage the exact candidate in the configured isolated checkout.
  The runner, checkout and command must obey LocalValidationWorker's trust
  requirements; do not run candidate-controlled scripts or expose operator
  files/credentials. Return `suite` for a single check or `suites` for the
  complete affected deterministic plan. Uncertain or broader validation holds the
  delivery; a confirmed failure is eligible only for trusted isolation. No
  results fall back to the external launcher or invent task failures. The
  approved command must exit 1 only for a confirmed test assertion failure;
  other nonzero statuses are not used to blame changesets.

  Set `:changeset_inventory` to a trusted ChangesetStore handle to read
  admitted commit objects and changed paths from its local bare repository.
  In this mode the launcher ready envelope carries `base`, `admitted`
  (rows with `id`, `dependencies`, `priority`, and either a `key` or an
  approved `worker` attempt identity), `excluded` and `completed`.
  It must supply only durable admission decisions. A verified local success
  hook may additionally report an imported `completed_commit` on a worker
  row so the intake and next candidate pickup require no manual commit list.
  Pending intents use the read-only reconciliation path.

  With a private `:integration_window` policy, the launcher receives the
  coordinator's monotonic `now_ms`. Ready replies supply `available_slots`,
  and each eligible (or admitted) row includes `queued_at_ms`, `urgent` and
  `components`. Use the supplied clock minus trusted queue age.

  `:speculative_validation` requires managed validation and the separate
  read-only `delivery_load_speculative` operation. The progress owner calls
  the adapter's `:load_speculative` with its independently verified pending
  predecessor. Results are bound to that predecessor, the observed actual
  target and the projected Git snapshot. The validation callback uses a
  separate evidence purpose and its keys are reserved for observation.
  """
  @spec build(term(), term()) :: result()
  def build(settings, plan), do: build(settings, plan, &TrustedAdapterCommand.run_diagnostic/3)

  @spec build(term(), term(), command()) :: result()
  def build(settings, %{operations: ops} = plan, command) when is_list(ops) and is_function(command, 3) do
    if settings?(settings) and Enum.all?(required_operations(settings), &(&1 in ops)) do
      {:ok, adapters(settings, plan, command)}
    else
      {:error, :invalid_delivery_adapter_settings}
    end
  end

  def build(_, _, _), do: {:error, :invalid_delivery_adapter_settings}

  @doc "Build the same managed validator for exact candidates prepared during failure isolation."
  @spec isolation_validator(map()) ::
          {:ok, (DeliveryCycle.scope(), DeliveryCycle.candidate(), :probe | :final -> term())} | {:error, :invalid_delivery_adapter_settings}
  def isolation_validator(%{managed_validation: %{settings: managed, job: builder}} = settings) do
    if validation_settings?(settings) do
      {:ok,
       fn
         scope, candidate, purpose when purpose in [:probe, :final] ->
           validate_managed(settings, managed, builder, scope, candidate, purpose)

         _, _, _ ->
           {:error, :unverified}
       end}
    else
      {:error, :invalid_delivery_adapter_settings}
    end
  end

  def isolation_validator(_), do: {:error, :invalid_delivery_adapter_settings}

  defp adapters(settings, plan, command) do
    run = fn scope, operation, payload -> run(settings, plan, command, scope, operation, payload) end

    %{
      load: fn scope, limit -> load(run, settings, scope, limit) end,
      prepare: fn scope, base, changesets -> prepare(settings, scope, base, changesets) end,
      validate: validation(settings, run),
      record_failures: fn scope, candidate, routes -> failures(run, scope, candidate, routes) end,
      claim: fn scope, intent -> claim(run, scope, intent) end,
      publish: fn scope, intent -> publish(settings, scope, intent) end,
      reconcile: fn scope, intent -> reconcile(settings, run, scope, intent) end,
      finish: fn scope, intent, verdict -> finish(run, scope, intent, verdict) end
    }
    |> bind_window(settings)
    |> bind_speculation(settings, run)
  end

  defp bind_window(adapters, %{integration_window: policy}) when is_map(policy),
    do: Map.put(adapters, :integration_window, policy)

  defp bind_window(adapters, _), do: adapters

  defp load(run, settings, scope, limit) when is_integer(limit) and limit in 1..128 do
    {request, clock} = queue_request(settings, limit)

    case run.(scope, "delivery_load", request) do
      {:ok, %{"status" => "ready"} = result} ->
        decode_ready(result, scope, limit, Map.get(settings, :changeset_inventory), clock)

      {:ok, %{"status" => "pending", "intent" => intent} = result} when map_size(result) == 3 ->
        with {:ok, decoded} <- decode_intent(intent), do: {:pending, decoded}

      {:error, {:launcher_unverified, _reason}} = refusal ->
        refusal

      _ ->
        {:error, :unverified}
    end
  end

  defp load(_, _, _, _), do: {:error, :unverified}

  defp queue_request(%{integration_window: policy}, limit) when is_map(policy) do
    now = System.monotonic_time(:millisecond)
    {%{"limit" => limit, "now_ms" => now}, now}
  end

  defp queue_request(_, limit), do: {%{"limit" => limit}, nil}

  defp decode_ready(result, scope, limit, store, nil), do: ready_inventory(result, scope, limit, store)

  defp decode_ready(result, scope, limit, store, clock) do
    row_field = if is_nil(store), do: "eligible", else: "admitted"

    with {slots, legacy} when is_integer(slots) and slots >= 0 <- Map.pop(result, "available_slots"),
         rows when is_integer(length(rows)) and length(rows) <= limit <- Map.get(legacy, row_field),
         {:ok, stripped} <- collect(rows, &decode_scheduling(&1, clock)),
         {bare, scheduling} <- Enum.unzip(stripped),
         by_id = Map.new(scheduling),
         true <- map_size(by_id) == length(rows),
         {:ready, inventory} <- ready_inventory(Map.put(legacy, row_field, bare), scope, limit, store) do
      {:ready, attach_scheduling(inventory, slots, by_id)}
    else
      _ -> {:error, :unverified}
    end
  end

  defp decode_scheduling(%{"id" => id, "queued_at_ms" => time, "urgent" => urgent, "components" => components} = row, clock)
       when is_integer(time) and time <= clock and is_boolean(urgent) do
    if components?(components) do
      bare = Map.drop(row, ["queued_at_ms", "urgent", "components"])
      scheduling = %{queued_at_ms: time, urgent: urgent, components: components}
      {:ok, {bare, {id, scheduling}}}
    else
      {:error, :unverified}
    end
  end

  defp decode_scheduling(_, _), do: {:error, :unverified}

  defp components?(components) do
    references?(components, 256) and components != [] and Enum.uniq(components) == components and
      Enum.all?(components, &(byte_size(&1) <= 256))
  end

  defp attach_scheduling(inventory, slots, by_id) do
    eligible = Enum.map(inventory.eligible, &Map.merge(&1, Map.fetch!(by_id, &1.id)))
    Map.merge(inventory, %{eligible: eligible, available_slots: slots})
  end

  defp ready_inventory(
         %{"base" => base, "eligible" => eligible, "completed" => completed} = result,
         _scope,
         limit,
         nil
       )
       when map_size(result) == 5,
       do: inventory(base, eligible, completed, limit)

  defp ready_inventory(result, scope, limit, store), do: ChangesetInventory.load(store, scope, result, limit)

  defp inventory(base, eligible, complete, limit)
       when is_list(eligible) and length(eligible) <= limit and is_list(complete) and length(complete) <= 2048 do
    with true <- sha?(base) and Enum.all?(complete, &reference?/1),
         {:ok, changes} <- collect(eligible, &changeset/1) do
      {:ready, %{base: base, eligible: changes, completed: MapSet.new(complete)}}
    else
      _ -> {:error, :unverified}
    end
  end

  defp inventory(_, _, _, _), do: {:error, :unverified}

  defp changeset(%{"id" => id, "commit" => commit, "paths" => paths, "dependencies" => deps, "priority" => priority} = change)
       when map_size(change) == 5 and is_integer(priority) and priority in -1000..1000 do
    if reference?(id) and sha?(commit) and references?(paths, 2048) and references?(deps, 128) do
      {:ok, %{id: id, commit: commit, paths: paths, dependencies: deps, priority: priority}}
    else
      {:error, :unverified}
    end
  end

  defp changeset(_), do: {:error, :unverified}

  defp references?(values, limit) when is_list(values) and length(values) <= limit, do: Enum.all?(values, &reference?/1)
  defp references?(_, _), do: false

  defp bind_speculation(adapters, %{speculative_validation: true, managed_validation: config} = settings, run) do
    archive = config.settings.archive
    capture = fn evidence -> archive.(Map.merge(evidence, %{purpose: :speculative, release_evidence: false})) end
    tagged = %{config.settings | archive: capture}

    Map.merge(adapters, %{
      load_speculative: fn scope, limit, pending -> load_speculative(run, settings, scope, limit, pending) end,
      validate_speculative: fn scope, candidate -> validate_speculative(settings, tagged, config.job, scope, candidate) end
    })
  end

  defp bind_speculation(adapters, _, _), do: adapters

  defp load_speculative(run, settings, scope, limit, pending) when is_integer(limit) and limit in 1..128 do
    with true <- scope?(settings, scope),
         {:ok, wire} <- predecessor_request(scope, pending),
         {:ok, base_tree} <- read_base_tree(settings, wire["base"]),
         {request, clock} = queue_request(settings, limit),
         {:ok, reply} <- run.(scope, @projection_operation, Map.put(request, "predecessor", wire)) do
      decode_projection(reply, wire, scope, limit, clock, base_tree)
    else
      _ -> {:error, :unverified}
    end
  end

  defp load_speculative(_, _, _, _, _), do: {:error, :unverified}

  defp predecessor_request(
         %{repository: repo, target: target},
         %{repository: repo, target: target, base: base, head: head, tree: tree}
       ) do
    if base != head and Enum.all?([base, head, tree], &sha?/1),
      do: {:ok, %{"base" => base, "head" => head, "tree" => tree}},
      else: {:error, :unverified}
  end

  defp predecessor_request(_, _), do: {:error, :unverified}

  defp decode_projection(
         %{
           "status" => "speculative",
           "actual_base" => observed,
           "predecessor" => %{"base" => old, "candidate" => projected} = predecessor,
           "base" => head,
           "base_tree" => tree,
           "available_slots" => slots
         } = reply,
         %{"base" => base, "head" => head, "tree" => tree},
         scope,
         limit,
         clock,
         base_tree
       )
       when map_size(reply) == 9 and map_size(predecessor) == 2 and is_integer(slots) and slots >= 0 do
    with {:ok, %{head: ^base, tree: ^base_tree} = actual} <- decode_snapshot(observed),
         {:ok, ^actual} <- decode_snapshot(old),
         {:ok, %{head: ^head, tree: ^tree} = target} <- decode_snapshot(projected),
         {:ready, inventory} <- projected_inventory(reply, scope, limit, clock),
         true <- projected_changes?(inventory) do
      projection = %{
        actual_base: actual,
        predecessor: %{base: actual, candidate: target},
        base_tree: tree,
        available_slots: slots
      }

      {:speculative, Map.merge(inventory, projection)}
    else
      _ -> {:error, :unverified}
    end
  end

  defp decode_projection(_, _, _, _, _, _), do: {:error, :unverified}

  defp projected_inventory(reply, scope, limit, clock) do
    fields = ["actual_base", "predecessor", "base_tree"]
    fields = if is_nil(clock), do: ["available_slots" | fields], else: fields
    ready = reply |> Map.drop(fields) |> Map.put("status", "ready")
    decode_ready(ready, scope, limit, nil, clock)
  end

  defp projected_changes?(inventory) do
    Enum.uniq_by(inventory.eligible, & &1.id) == inventory.eligible and
      Enum.uniq_by(inventory.eligible, & &1.commit) == inventory.eligible and
      Enum.all?(inventory.eligible, &(&1.commit != inventory.base and not MapSet.member?(inventory.completed, &1.id)))
  end

  defp decode_snapshot(%{"head" => head, "tree" => tree} = snapshot) when map_size(snapshot) == 2 do
    if sha?(head) and sha?(tree), do: {:ok, %{head: head, tree: tree}}, else: {:error, :unverified}
  end

  defp decode_snapshot(_), do: {:error, :unverified}

  defp read_base_tree(settings, base) do
    bounded(prepare_timeout(settings), fn ->
      env =
        System.get_env()
        |> Map.new(fn {name, _} -> {name, nil} end)
        |> Map.merge(%{
          "PATH" => "/usr/bin:/bin",
          "LC_ALL" => "C",
          "GIT_CONFIG_NOSYSTEM" => "1",
          "GIT_CONFIG_GLOBAL" => "/dev/null",
          "GIT_NO_LAZY_FETCH" => "1",
          "GIT_NO_REPLACE_OBJECTS" => "1",
          "GIT_ALLOW_PROTOCOL" => ""
        })

      argv = ["-C", settings.checkout, "rev-parse", "--verify", "--end-of-options", base <> "^{tree}"]

      with {<<tree::binary-size(40), "\n">>, 0} <- System.cmd("git", argv, env: env, stderr_to_stdout: true),
           true <- sha?(tree) do
        {:ok, tree}
      else
        _ -> {:error, :unverified}
      end
    end)
  end

  defp prepare(settings, scope, base, changesets) do
    if scope?(settings, scope) and sha?(base) and changesets?(changesets) do
      timeout = prepare_timeout(settings)
      bounded(timeout, fn -> BatchCandidate.prepare(settings.checkout, base, changesets, settings.identity) end)
    else
      {:error, :unverified}
    end
  end

  defp prepare_timeout(settings), do: Map.get(settings, :prepare_timeout_ms, 15_000)

  defp bounded(timeout, action) do
    tag = make_ref()
    {pid, reference} = spawn_monitor(fn -> exit({tag, action.()}) end)

    receive do
      {:DOWN, ^reference, :process, ^pid, {^tag, result}} -> result
      {:DOWN, ^reference, :process, ^pid, _} -> {:error, :unverified}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(reference, [:flush])
        {:error, :unverified}
    end
  end

  defp required_operations(%{speculative_validation: true}), do: [@projection_operation | List.delete(@operations, "delivery_validate")]
  defp required_operations(%{managed_validation: %{}}), do: List.delete(@operations, "delivery_validate")
  defp required_operations(_), do: @operations

  defp validation(%{managed_validation: %{settings: managed, job: builder}} = settings, _run) do
    fn scope, candidate ->
      case validate_managed(settings, managed, builder, scope, candidate, :delivery) do
        {:failed, evidence} -> {:isolate, evidence}
        result -> result
      end
    end
  end

  defp validation(_settings, run), do: fn scope, candidate -> validate(run, scope, candidate) end

  defp validate_speculative(settings, managed, builder, scope, candidate) do
    with {:ok, %{key: key} = receipt} <- validate_managed(settings, managed, builder, scope, candidate, :speculative),
         true <- ValidationReuse.speculative_key?(key) do
      {:ok, Map.put(receipt, :release_evidence, false)}
    else
      _ -> {:error, :unverified}
    end
  end

  defp validate_managed(settings, managed, builder, scope, candidate, purpose) do
    with true <- scope?(settings, scope),
         {:ok, _} <- encode_candidate(candidate),
         {:ok, job} <- builder.(scope, candidate),
         {:ok, job} <- exact_validation_job(scope, candidate, job, purpose) do
      managed_verdict(ManagedValidation.run(managed, job), snapshot(scope, candidate), purpose)
    else
      _ -> {:error, :unverified}
    end
  catch
    _, _ -> {:error, :unverified}
  end

  defp managed_verdict({:passed, %{outcome: :passed, key: key}}, exact, purpose) do
    if ValidationReuse.speculative_key?(key) == (purpose == :speculative),
      do: {:ok, %{snapshot: exact, outcome: :passed, key: key}},
      else: {:error, :unverified}
  end

  defp managed_verdict({:failed, %{candidate: %{head: head, tree: tree}, exit_code: 1} = evidence}, %{head: head, tree: tree} = exact, _),
    do: {:failed, %{snapshot: exact, outcome: :failed, log_ref: Map.get(evidence, :log_ref)}}

  defp managed_verdict(_, _, _), do: {:error, :unverified}

  defp exact_validation_job(scope, %{head: head, tree: tree} = candidate, job, purpose) do
    with %{candidate: %{head: ^head, tree: ^tree} = source, owner: owner}
         when is_binary(owner) and byte_size(owner) in 1..256 <- job,
         true <- map_size(source) == 2,
         %{validation_input: %{inputs: inputs} = input} when is_map(inputs) <- job,
         false <- Map.has_key?(input, :purpose) do
      digest = identity_digest({:managed_delivery_v1, scope, candidate, purpose})
      owner = identity_digest({:managed_owner_v1, scope, candidate, purpose, owner})

      input = %{input | inputs: Map.put(inputs, "symphony.exact-delivery", digest)}
      input = if purpose == :speculative, do: Map.put(input, :purpose, :speculative), else: input

      exact = %{
        owner: owner,
        complete: true,
        cache_scope: scope,
        fresh: purpose in [:final, :speculative] or Map.get(job, :fresh) == true,
        validation_input: input
      }

      {:ok, Map.merge(job, exact)}
    else
      _ -> {:error, :unverified}
    end
  end

  defp identity_digest(value), do: value |> :erlang.term_to_binary([:deterministic]) |> ValidationReuse.digest()

  defp validate(run, scope, candidate) do
    with {:ok, json} <- encode_candidate(candidate),
         {:ok, %{"candidate" => ^json} = reply} <- run.(scope, "delivery_validate", %{"candidate" => json}) do
      validation_reply(reply, scope, candidate)
    else
      _ -> {:error, :unverified}
    end
  end

  defp validation_reply(%{"status" => "passed", "key" => key} = reply, scope, candidate) when map_size(reply) == 4 do
    if publication_key?(key),
      do: {:ok, %{snapshot: snapshot(scope, candidate), outcome: :passed, key: key}},
      else: {:error, :unverified}
  end

  defp validation_reply(%{"status" => "failed", "routes" => routes} = reply, _, candidate) when map_size(reply) == 4 do
    with {:ok, exact} <- decode_routes(routes, candidate), do: {:failed, exact}
  end

  defp validation_reply(_, _, _), do: {:error, :unverified}

  defp failures(run, scope, candidate, routes) do
    with {:ok, json} <- encode_candidate(candidate),
         {:ok, encoded} <- encode_routes(routes, candidate),
         {:ok, %{"status" => "recorded", "candidate" => ^json, "routes" => ^encoded} = reply}
         when map_size(reply) == 4 <-
           run.(scope, "delivery_failure", %{"candidate" => json, "routes" => encoded}) do
      :ok
    else
      _ -> {:error, :unverified}
    end
  end

  defp claim(run, scope, intent) do
    with {:ok, json} <- encode_intent(scope, intent) do
      case run.(scope, "delivery_claim", %{"intent" => json}) do
        {:ok, %{"intent" => ^json, "status" => "claimed"} = reply} when map_size(reply) == 3 -> :claimed
        {:ok, %{"intent" => ^json, "status" => "existing"} = reply} when map_size(reply) == 3 -> {:existing, intent}
        _ -> {:error, :unverified}
      end
    end
  end

  defp publish(settings, scope, intent) do
    with true <- scope?(settings, scope),
         {:ok, _} <- encode_intent(scope, intent) do
      exact = snapshot(scope, intent.candidate)
      ref = candidate_ref(settings, exact.head)

      case OperatorPublication.publish(settings.publication, exact) do
        {:ok, %{candidate_ref: ^ref, pull_request: pr}} -> draft_verdict(exact, pr)
        {:error, :stale_base} -> :stale
        {:error, :stale_target} -> :stale
        _ -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp draft_verdict(%{base: base} = exact, %{status: :awaiting_admission, number: number, url: url, draft: true, target_head: base})
       when is_integer(number) and number in 1..2_147_483_647 do
    if url == pr_url(exact.repository, number), do: {:accepted, url}, else: :unknown
  end

  defp draft_verdict(_, _), do: :unknown

  defp reconcile(settings, run, scope, intent) do
    with {:ok, json} <- encode_intent(scope, intent),
         ref <- candidate_ref(settings, intent.candidate.head),
         {:ok, %{"intent" => ^json, "status" => "found", "number" => number, "candidate_ref" => ^ref} = reply}
         when map_size(reply) == 5 and is_integer(number) and number in 1..2_147_483_647 <-
           run.(scope, "delivery_reconcile", %{"intent" => json}),
         exact <- Map.put(snapshot(scope, intent.candidate), :number, number),
         {:ok, %{candidate: ^exact, state: :draft, current_base: base}} <- OperatorBatchRead.read(settings, exact),
         true <- base == exact.base do
      {:accepted, pr_url(scope.repository, number)}
    else
      _ -> :unknown
    end
  end

  defp finish(run, scope, intent, verdict) do
    with {:ok, json} <- encode_intent(scope, intent),
         {:ok, encoded} <- encode_verdict(scope, verdict),
         {:ok, %{"intent" => ^json, "verdict" => ^encoded, "status" => "finished"} = reply}
         when map_size(reply) == 4 <-
           run.(scope, "delivery_finish", %{"intent" => json, "verdict" => encoded}) do
      :ok
    else
      _ -> {:error, :unverified}
    end
  end

  defp encode_verdict(%{repository: repo}, {:accepted, url}) when is_binary(url) do
    root = "https://github.com/#{repo}/pull/"

    case url do
      <<^root::binary-size(byte_size(root)), number::binary>> ->
        if Regex.match?(~r/\A[1-9][0-9]{0,9}\z/, number),
          do: {:ok, %{"status" => "accepted", "reference" => url}},
          else: {:error, :unverified}

      _ ->
        {:error, :unverified}
    end
  end

  defp encode_verdict(_, :stale), do: {:ok, %{"status" => "stale"}}
  defp encode_verdict(_, :rejected), do: {:ok, %{"status" => "rejected"}}
  defp encode_verdict(_, _), do: {:error, :unverified}

  defp encode_intent(scope, %{id: id, candidate: candidate, validation_key: key} = intent) when map_size(intent) == 3 do
    with {:ok, json} <- encode_candidate(candidate),
         %{repository: repo, target: target} <- scope,
         true <- publication_key?(key) and id == intent_id(repo, target, candidate) do
      {:ok, %{"id" => id, "candidate" => json, "validation_key" => key}}
    else
      _ -> {:error, :unverified}
    end
  end

  defp encode_intent(_, _), do: {:error, :unverified}

  defp decode_intent(%{"id" => id, "candidate" => candidate, "validation_key" => key} = intent) when map_size(intent) == 3 do
    with {:ok, exact} <- decode_candidate(candidate),
         true <- is_binary(id) and Regex.match?(~r/\A[0-9a-f]{64}\z/, id) and publication_key?(key) do
      {:ok, %{id: id, candidate: exact, validation_key: key}}
    else
      _ -> {:error, :unverified}
    end
  end

  defp decode_intent(_), do: {:error, :unverified}

  defp intent_id(repo, target, candidate) do
    %{base: base, head: head, tree: tree, changesets: changesets} = candidate
    data = {:delivery_cycle_v1, repo, target, base, head, tree, changesets}
    :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic])) |> Base.encode16(case: :lower)
  end

  defp encode_candidate(%{base: base, head: head, tree: tree, changesets: changesets} = candidate) when map_size(candidate) == 4 do
    if base != head and Enum.all?([base, head, tree], &sha?/1) and changesets?(changesets) do
      {:ok, %{"base" => base, "head" => head, "tree" => tree, "changesets" => changesets}}
    else
      {:error, :unverified}
    end
  end

  defp encode_candidate(_), do: {:error, :unverified}

  defp decode_candidate(%{"base" => base, "head" => head, "tree" => tree, "changesets" => changesets} = json)
       when map_size(json) == 4 do
    candidate = %{base: base, head: head, tree: tree, changesets: changesets}
    with {:ok, ^json} <- encode_candidate(candidate), do: {:ok, candidate}
  end

  defp decode_candidate(_), do: {:error, :unverified}

  defp decode_routes(routes, candidate), do: route_list(routes, candidate, &decode_route/1)

  defp encode_routes(routes, candidate) do
    route_list(routes, candidate, fn
      %{id: id, commit: commit, kind: :fails_alone} = route when map_size(route) == 3 ->
        validate_route(id, commit, "fails_alone")

      %{id: id, commit: commit, kind: :interaction} = route when map_size(route) == 3 ->
        validate_route(id, commit, "interaction")

      _ ->
        {:error, :unverified}
    end)
  end

  defp validate_route(id, commit, kind) do
    if reference?(id) and sha?(commit),
      do: {:ok, %{"id" => id, "commit" => commit, "kind" => kind}},
      else: {:error, :unverified}
  end

  defp decode_route(%{"id" => id, "commit" => commit, "kind" => kind} = route)
       when map_size(route) == 3 and kind in ["fails_alone", "interaction"] do
    with {:ok, _} <- validate_route(id, commit, kind) do
      kind = if kind == "fails_alone", do: :fails_alone, else: :interaction
      {:ok, %{id: id, commit: commit, kind: kind}}
    end
  end

  defp decode_route(_), do: {:error, :unverified}

  defp route_list([_ | _] = routes, candidate, decoder) when is_list(routes) and length(routes) <= 32 do
    with {:ok, exact} <- collect(routes, decoder),
         true <- Enum.all?(exact, &(route_commit(&1) in candidate.changesets)) do
      {:ok, exact}
    else
      _ -> {:error, :unverified}
    end
  end

  defp route_list(_, _, _), do: {:error, :unverified}

  defp route_commit(%{commit: commit}), do: commit
  defp route_commit(%{"commit" => commit}), do: commit

  defp collect(items, decoder) do
    items
    |> Enum.reduce_while([], fn item, acc ->
      case decoder.(item) do
        {:ok, entry} -> {:cont, [entry | acc]}
        _ -> {:halt, :invalid}
      end
    end)
    |> case do
      :invalid -> {:error, :unverified}
      records -> {:ok, Enum.reverse(records)}
    end
  end

  defp snapshot(scope, candidate), do: Map.merge(scope, Map.take(candidate, [:base, :head, :tree]))

  defp run(settings, plan, command, %{repository: repo, target: target} = scope, operation, params) do
    if scope?(settings, scope) do
      exact = %{"repository" => repo, "target" => target}

      case command.(plan, operation, Map.put(params, "scope", exact)) do
        {:ok, %{"scope" => ^exact}} = response ->
          response

        {:error, {:launcher_unverified, reason}} = refusal
        when is_launcher_refusal(reason) ->
          refusal

        _ ->
          {:error, :unverified}
      end
    else
      {:error, :unverified}
    end
  catch
    _, _ -> {:error, :unverified}
  end

  defp run(_, _, _, _, _, _), do: {:error, :unverified}

  defp candidate_ref(settings, head), do: "refs/heads/#{settings.candidate_namespace}/#{head}"
  defp pr_url(repo, number), do: "https://github.com/#{repo}/pull/#{number}"

  defp scope?(%{repository: repo, target: target}, %{repository: repo, target: target} = scope), do: map_size(scope) == 2
  defp scope?(_, _), do: false

  defp settings?(%{repository: repo, target: target, candidate_namespace: ns, actor_id: actor} = settings) do
    repo?(repo) and branches?(target, ns) and is_integer(actor) and actor > 0 and local_settings?(settings) and
      validation_settings?(settings) and inventory_settings?(settings) and adaptive_settings?(settings)
  end

  defp settings?(_), do: false

  defp adaptive_settings?(settings) do
    window_policy?(Map.get(settings, :integration_window)) and speculative_settings?(settings)
  end

  defp window_policy?(nil), do: true

  defp window_policy?(policy) when is_map(policy) and map_size(policy) == 4 do
    IntegrationWindow.decide([], Map.put(policy, :max_batch, 1), %{now_ms: 0, available_slots: 0}) == {:wait, :empty}
  end

  defp window_policy?(_), do: false

  defp speculative_settings?(%{speculative_validation: true, managed_validation: %{settings: %{archive: archive}}}),
    do: is_function(archive, 1)

  defp speculative_settings?(settings), do: Map.get(settings, :speculative_validation, false) == false

  defp inventory_settings?(%{repository: repository, changeset_inventory: %ChangesetStore{repository: repository}}),
    do: true

  defp inventory_settings?(settings), do: not Map.has_key?(settings, :changeset_inventory)

  defp validation_settings?(%{checkout: operator, managed_validation: %{settings: managed, job: builder}}) do
    with %{launch: %{checkout: checkout}, components: _, suites: _, global_paths: _} <- managed,
         true <- is_function(builder, 2) and absolute?(checkout) do
      separate_checkouts?(Path.expand(operator), Path.expand(checkout))
    else
      _ -> false
    end
  end

  defp validation_settings?(settings), do: not Map.has_key?(settings, :managed_validation)

  defp separate_checkouts?(operator, checkout) do
    operator != checkout and
      not String.starts_with?(checkout, String.trim_trailing(operator, "/") <> "/") and
      not String.starts_with?(operator, String.trim_trailing(checkout, "/") <> "/")
  end

  defp local_settings?(%{checkout: checkout, identity: identity, publication: pub, gh_path: gh} = settings) do
    timeout = Map.get(settings, :prepare_timeout_ms, 15_000)

    absolute?(checkout) and identity?(identity) and is_pid(pub) and absolute?(gh) and
      is_integer(timeout) and timeout in 1..120_000
  end

  defp local_settings?(_), do: false

  defp branches?(target, ns) do
    BranchName.valid?(target) and BranchName.valid?(ns) and target != ns and
      not String.starts_with?(target, ns <> "/") and not String.starts_with?(ns, target <> "/")
  end

  defp identity?(%{name: name, email: email, timestamp: date}),
    do: reference?(name) and reference?(email) and String.contains?(email, "@") and is_integer(date) and date >= 0

  defp identity?(_), do: false

  defp changesets?([_ | _] = values) when is_list(values) and length(values) <= 32,
    do: Enum.uniq(values) == values and Enum.all?(values, &sha?/1)

  defp changesets?(_), do: false

  defp absolute?(value), do: is_binary(value) and String.starts_with?(value, "/") and not String.contains?(value, <<0>>)
  defp repo?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)
  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)

  defp publication_key?(key), do: reference?(key) and not ValidationReuse.speculative_key?(key)

  defp reference?(value) do
    is_binary(value) and byte_size(value) in 1..512 and String.valid?(value) and
      not Regex.match?(~r/[\x00-\x1f\x7f]/u, value)
  end
end
