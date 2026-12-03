defmodule SymphonyElixir.ManagedValidationTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{ExecutionRegistry, ManagedValidation, ValidationLeases, ValidationReceiptStore}

  @candidate %{head: String.duplicate("a", 40), tree: String.duplicate("b", 40)}
  @snapshot Map.put(@candidate, :tracked_clean, true)
  @digest String.duplicate("f", 64)
  @placement %{architecture: "arm64", isolation_pool: "private", slots: 1}

  setup do
    dir = Path.join(System.tmp_dir!(), "managed-validation-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    checkout = Path.join(dir, "checkout")
    File.mkdir!(checkout)
    File.chmod!(checkout, 0o700)

    verifier = fn
      %{proof: "trusted:" <> key, key: key} -> :ok
      _ -> {:error, :untrusted}
    end

    {:ok, receipt_store} = ValidationReceiptStore.open(dir, verifier)
    ledger = start_supervised!({ValidationLeases, {Path.join(dir, "validation.dets"), verifier}})
    {registry, capacity} = registry(:local_validation)
    parent = self()
    bins = Map.new(["printf", "false", "sleep"], &{&1, immutable_tool(&1, dir)})

    launch = %{
      checkout: checkout,
      owner_uid: File.stat!(checkout).uid,
      commands: %{"unit" => {bins["printf"], ["ok"]}},
      snapshot: fn ^checkout -> {:ok, @snapshot} end,
      timeout_ms: 2_000,
      log_bytes: 256
    }

    settings = %{
      registry: registry,
      validation_leases: ledger,
      receipt_store: receipt_store,
      worker_id: "mac",
      launch: launch,
      archive: fn evidence ->
        send(parent, {:archived, evidence})

        case evidence do
          %{outcome: :passed, key: key} -> {:ok, %{}, "trusted:" <> key}
          %{outcome: :failed} -> {:ok, :terminal}
        end
      end,
      components: %{"app" => %{paths: ["app"], depends_on: []}},
      suites: %{
        "unit" => %{components: ["app"], kind: :deterministic},
        "live" => %{components: :all, kind: :live}
      },
      global_paths: []
    }

    job = %{
      owner: "owner-1",
      candidate: @candidate,
      changed_paths: ["app/thing"],
      suite: "unit",
      placement: @placement,
      validation_input: %{
        architecture: "arm64",
        inputs: %{"manifest" => @digest},
        mode: :deterministic,
        toolchain: @digest,
        environment: @digest,
        policy: @digest
      }
    }

    %{settings: settings, job: job, capacity: capacity, bins: bins, dir: dir}
  end

  test "archives exact result, releases the slot and never launches the same validation twice", ctx do
    assert {:passed, receipt} = ManagedValidation.run(ctx.settings, ctx.job)
    key = receipt.key
    assert_received {:archived, %{key: ^key, outcome: :passed, evidence: %{candidate: @candidate, command_id: "unit"}}}
    assert File.regular?(Path.join(ctx.dir, key <> ".json"))
    assert {:released, _} = capacity(ctx.capacity, ctx.job.owner)

    duplicate = %{ctx.job | owner: "owner-2"}
    assert ManagedValidation.run(ctx.settings, duplicate) == {:hold, :validation_already_claimed}
    assert {:released, _} = capacity(ctx.capacity, duplicate.owner)
    refute_received {:archived, _}
  end

  test "a different source does not reuse the prior successful receipt", ctx do
    assert {:passed, first} = ManagedValidation.run(ctx.settings, ctx.job)
    other = %{@candidate | head: String.duplicate("c", 40)}
    launch = %{ctx.settings.launch | snapshot: fn _ -> {:ok, Map.put(other, :tracked_clean, true)} end}
    job = %{ctx.job | owner: "owner-2", candidate: other}
    assert {:passed, second} = ManagedValidation.run(%{ctx.settings | launch: launch}, job)
    refute second.key == first.key
  end

  test "requires a deterministic in-scope suite and a validated candidate before claiming capacity", ctx do
    assert ManagedValidation.run(ctx.settings, %{ctx.job | suite: "live"}) == {:error, :suite_not_eligible}

    assert ManagedValidation.run(ctx.settings, %{ctx.job | changed_paths: [".github/workflows/ci.yml"]}) ==
             {:error, :full_validation_required}

    assert ManagedValidation.run(ctx.settings, %{ctx.job | candidate: %{@candidate | head: "HEAD"}}) ==
             {:error, :invalid_validation_input}

    job = ctx.job
    invalid = put_in(job.validation_input.toolchain, "unverified")
    assert ManagedValidation.run(ctx.settings, invalid) == {:error, :invalid_validation_input}
    assert ManagedValidation.run(%{ctx.settings | launch: %{}}, ctx.job) == {:error, :invalid_validation_input}
    assert ManagedValidation.run(ctx.settings, %{}) == {:error, :invalid_job}
    assert ManagedValidation.run(%{}, ctx.job) == {:error, :invalid_job}
    assert capacity(ctx.capacity, ctx.job.owner) == nil
  end

  test "does not run on a mismatched local adapter or worker", ctx do
    {registry, state} = registry(:other_adapter)
    assert ManagedValidation.run(%{ctx.settings | registry: registry}, ctx.job) == {:error, :local_worker_mismatch}
    assert {:released, _} = capacity(state, ctx.job.owner)
    refute_received {:archived, _}
  end

  test "uncertain execution never archives or releases capacity, nor runs again", ctx do
    launch = %{ctx.settings.launch | commands: %{"unit" => {ctx.bins["sleep"], ["1"]}}, timeout_ms: 25}
    assert ManagedValidation.run(%{ctx.settings | launch: launch}, ctx.job) == {:hold, :execution_unknown}
    assert {:active, _} = capacity(ctx.capacity, ctx.job.owner)
    assert ManagedValidation.run(ctx.settings, ctx.job) == {:hold, :lease_already_recorded}
    refute_received {:archived, _}
  end

  test "a failed but archived terminal run releases only its capacity, not reusable evidence", ctx do
    launch = %{ctx.settings.launch | commands: %{"unit" => {ctx.bins["false"], []}}}
    settings = %{ctx.settings | launch: launch}
    assert {:failed, %{exit_code: 1}} = ManagedValidation.run(settings, ctx.job)
    assert_received {:archived, %{outcome: :failed}}
    assert {:released, _} = capacity(ctx.capacity, ctx.job.owner)

    assert ManagedValidation.run(settings, %{ctx.job | owner: "owner-2"}) == {:hold, :validation_already_claimed}
  end

  test "a rejected proof or archive exception retains the capacity reservation", ctx do
    bad = %{ctx.settings | archive: fn _ -> {:ok, %{}, "forged"} end}
    assert ManagedValidation.run(bad, ctx.job) == {:hold, :receipt_unknown}
    assert {:active, _} = capacity(ctx.capacity, ctx.job.owner)
    assert [] = Path.wildcard(Path.join(ctx.dir, "*.json"))
  end

  test "unavailable durable ledger holds the execution grant", ctx do
    settings = %{ctx.settings | validation_leases: :missing_validation_ledger}
    assert ManagedValidation.run(settings, ctx.job) == {:hold, :coordinator_unknown}
    assert {:active, _} = capacity(ctx.capacity, ctx.job.owner)
    refute_received {:archived, _}
  end

  test "validation reservation errors release unstarted capacity; dispatch errors keep it", ctx do
    refusal = ledger_double(%{reserve: {:error, :unavailable}})
    settings = %{ctx.settings | validation_leases: refusal}
    assert ManagedValidation.run(settings, ctx.job) == {:hold, :validation_unavailable}
    assert {:released, _} = capacity(ctx.capacity, ctx.job.owner)

    dispatch = ledger_double(%{reserve: {:ok, {:reserved, "owner-2"}}, start: {:error, :unknown}})
    settings = %{ctx.settings | validation_leases: dispatch}
    assert ManagedValidation.run(settings, %{ctx.job | owner: "owner-2"}) == {:hold, :dispatch_unknown}
    assert {:active, _} = capacity(ctx.capacity, "owner-2")
    refute_received {:archived, _}
  end

  test "failed runs hold capacity if archive or durable terminal transition is uncertain", ctx do
    launch = %{ctx.settings.launch | commands: %{"unit" => {ctx.bins["false"], []}}}
    settings = %{ctx.settings | launch: launch, archive: fn _ -> raise "unavailable" end}
    assert ManagedValidation.run(settings, ctx.job) == {:hold, :receipt_unknown}
    assert {:active, _} = capacity(ctx.capacity, ctx.job.owner)

    {registry, state} = registry(:local_validation, :other_worker)

    ledger =
      ledger_double(%{
        reserve: {:ok, {:reserved, "owner-2"}},
        start: {:ok, :dispatch},
        uncertain: {:error, :unavailable}
      })

    settings = %{ctx.settings | launch: launch, registry: registry, validation_leases: ledger}
    assert ManagedValidation.run(settings, %{ctx.job | owner: "owner-2"}) == {:hold, :receipt_unknown}
    assert {:active, _} = capacity(state, "owner-2")
  end

  test "a durable receipt does not imply capacity was released", ctx do
    {registry, state} = registry(:local_validation, :unknown_release, true)
    assert ManagedValidation.run(%{ctx.settings | registry: registry}, ctx.job) == {:hold, :capacity_unknown}
    assert {:active, _} = capacity(state, ctx.job.owner)
    assert [_] = Path.wildcard(Path.join(ctx.dir, "*.json"))
  end

  defmodule LedgerDouble do
    use GenServer

    def start_link(replies), do: GenServer.start_link(__MODULE__, replies)

    @impl true
    def init(replies), do: {:ok, replies}

    @impl true
    def handle_call({_, _, action}, _from, replies) do
      key = if is_tuple(action), do: elem(action, 0), else: action
      {:reply, Map.get(replies, key, {:error, :unexpected}), replies}
    end
  end

  defp ledger_double(replies),
    do: start_supervised!({LedgerDouble, replies}, id: {LedgerDouble, make_ref()})

  defp registry(adapter, identity \\ nil, fail_release \\ false) do
    identity = identity || adapter
    state = start_supervised!({Agent, fn -> {0, %{}} end}, id: {Agent, identity})
    worker = Map.merge(Map.delete(@placement, :slots), %{id: "mac", tier: :local, free_slots: 1, cost_score: 0, queue_depth: 0})

    opts = %{
      workers: [%{placement: worker, adapter: adapter}],
      clock: fn -> 100 end,
      stale_after_ms: 20,
      load: fn ->
        {revision, entries} = Agent.get(state, & &1)
        {:ok, revision, entries}
      end,
      compare_and_swap: fn revision, entries ->
        Agent.get_and_update(state, fn
          {^revision, _} = before when fail_release and revision == 1 -> {:unknown, before}
          {^revision, _} -> {:ok, {revision + 1, entries}}
          existing -> {:unknown, existing}
        end)
      end
    }

    pid = start_supervised!({ExecutionRegistry, opts}, id: {ExecutionRegistry, identity})
    assert ExecutionRegistry.heartbeat(pid, "mac", adapter, 100, 1, 0) == :ok
    {pid, state}
  end

  defp capacity(state, owner), do: Agent.get(state, fn {_rev, entries} -> Map.get(entries, owner) end)

  defp immutable_tool(name, dir) do
    found = System.find_executable(name)

    case :os.type() do
      {:unix, :darwin} ->
        found

      _ ->
        path = Path.join(dir, name)
        File.cp!(found, path)
        File.chmod!(path, 0o700)
        path
    end
  end
end
