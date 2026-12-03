defmodule SymphonyElixir.ManagedValidationTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{ExecutionRegistry, ManagedValidation, ValidationLeases, ValidationReceiptStore, ValidationReuse}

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

    producer = :crypto.strong_rand_bytes(32)

    verifier = fn %{proof: proof, key: key, artifacts: artifacts} ->
      if proof == attest(producer, key, artifacts), do: :ok, else: {:error, :untrusted}
    end

    {:ok, receipt_store} = ValidationReceiptStore.open(dir, verifier)
    ledger = start_supervised!({ValidationLeases, {Path.join(dir, "validation.dets"), verifier}})
    {registry, capacity} = registry(:local_validation)
    parent = self()
    bins = Map.new(["printf", "false", "sleep", "awk"], &{&1, immutable_tool(&1, dir)})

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
          %{outcome: :passed, key: key} ->
            artifacts = Map.get(evidence, :artifacts, %{})
            {:ok, artifacts, attest(producer, key, artifacts)}

          %{outcome: :failed} ->
            {:ok, :terminal}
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

    ambiguous = Map.put(ctx.job, :suites, ["unit", "live"])
    assert ManagedValidation.run(ctx.settings, ambiguous) == {:error, :suite_not_eligible}

    incomplete = %{ctx.settings.launch | commands: %{}}
    assert ManagedValidation.run(%{ctx.settings | launch: incomplete}, ctx.job) == {:error, :invalid_validation_input}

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

  test "a failure in a later selected suite archives the incomplete plan without a passing receipt", ctx do
    launch = %{ctx.settings.launch | commands: Map.put(ctx.settings.launch.commands, "verify", {ctx.bins["false"], []})}
    deterministic = %{components: ["app"], kind: :deterministic}
    settings = %{ctx.settings | launch: launch, suites: %{"unit" => deterministic, "verify" => deterministic}}
    job = ctx.job |> Map.delete(:suite) |> Map.put(:suites, ["verify", "unit"])

    assert {:failed, %{command_id: "verify", exit_code: 1}} = ManagedValidation.run(settings, job)

    assert_received {:archived,
                     %{
                       outcome: :failed,
                       evidence: %{
                         candidate: @candidate,
                         selected: ["unit", "verify"],
                         suites: [%{command_id: "unit", exit_code: 0}, %{command_id: "verify", exit_code: 1}]
                       }
                     }}

    assert [] = Path.wildcard(Path.join(ctx.dir, "*.json"))
    assert {:released, _} = capacity(ctx.capacity, job.owner)
  end

  test "exports exact bytes, reuses authenticated artifacts, and shares only the tool cache across source changes", ctx do
    staging = private_sibling(ctx.dir, "export")
    tools = private_sibling(ctx.dir, "tools")

    program = """
    BEGIN {
      dir = ENVIRON["SYMPHONY_VALIDATION_OUTPUT_DIR"]
      cache = ENVIRON["CCACHE_DIR"]
      if (dir == "" || cache == "") exit 2
      print cache
      printf "built" > (dir "/bundle")
    }
    """

    launch = %{ctx.settings.launch | commands: %{"unit" => {ctx.bins["awk"], [program]}}}

    settings =
      Map.merge(ctx.settings, %{
        launch: launch,
        artifact_cache: %{staging_root: staging, outputs: ["bundle"]},
        tool_cache: %{root: tools, kind: :ccache}
      })

    digest = ValidationReuse.digest("built")
    assert {:passed, first} = ManagedValidation.run(settings, ctx.job)
    assert first.artifacts == %{"bundle" => digest}
    assert_received {:archived, %{input: input, artifacts: %{"bundle" => ^digest}, evidence: first_run}}
    assert {:ok, ^first} = ValidationReceiptStore.fetch_artifacts(settings.receipt_store, input, ["bundle"])
    assert {:ok, "built"} = ValidationReceiptStore.read_artifact(settings.receipt_store, digest)
    assert [cache_dir] = File.ls!(tools)
    assert first_run.output_sha256 == ValidationReuse.digest(Path.join(tools, cache_dir) <> "
")
    assert [] = File.ls!(staging)

    cache_path = Path.join(tools, cache_dir)
    File.rmdir!(cache_path)
    File.write!(cache_path, "execution storage unavailable")
    assert {:passed, ^first} = ManagedValidation.run(settings, %{ctx.job | owner: "cached"})
    assert {:released, _} = capacity(ctx.capacity, "cached")
    refute_received {:archived, _}

    File.rm!(cache_path)
    File.mkdir!(cache_path)
    File.chmod!(cache_path, 0o700)

    assert {:hold, :validation_already_claimed} =
             ManagedValidation.run(settings, Map.merge(ctx.job, %{owner: "fresh", fresh: true}))

    refute_received {:archived, _}

    # Simulate a concurrent producer observing a newly created namespace before chmod.
    File.chmod!(Path.join(tools, cache_dir), 0o755)
    other = %{@candidate | head: String.duplicate("c", 40)}
    launch = %{launch | snapshot: fn _ -> {:ok, Map.put(other, :tracked_clean, true)} end}
    assert {:passed, second} = ManagedValidation.run(%{settings | launch: launch}, %{ctx.job | candidate: other, owner: "other-source"})
    assert_received {:archived, %{evidence: second_run}}
    assert first.key != second.key
    assert first_run.output_sha256 == second_run.output_sha256
    assert [^cache_dir] = File.ls!(tools)
    assert ValidationReceiptStore.private_directory?(Path.join(tools, cache_dir))
    assert [_] = Path.wildcard(Path.join(ctx.dir, "*.blob"))

    job = ctx.job
    changed_toolchain = put_in(job.validation_input.toolchain, ValidationReuse.digest("other compiler"))
    assert {:passed, third} = ManagedValidation.run(settings, %{changed_toolchain | owner: "other-toolchain"})
    assert_received {:archived, %{evidence: third_run}}
    assert third.key != first.key
    refute third_run.output_sha256 == first_run.output_sha256
    assert length(File.ls!(tools)) == 2

    File.write!(Path.join(ctx.dir, digest <> ".blob"), "tampered")
    assert {:hold, :validation_already_claimed} = ManagedValidation.run(settings, %{ctx.job | owner: "corrupt"})
    refute_received {:archived, _}
  end

  test "reconciles an exact completed ledger receipt after a read-only cache miss", ctx do
    staging = private_sibling(ctx.dir, "receipt-race")
    program = ~s|BEGIN { print "bundle" > (ENVIRON["SYMPHONY_VALIDATION_OUTPUT_DIR"] "/bundle") }|
    launch = %{ctx.settings.launch | commands: %{"unit" => {ctx.bins["awk"], [program]}}}
    settings = Map.put(%{ctx.settings | launch: launch}, :artifact_cache, %{staging_root: staging, outputs: ["bundle"]})

    assert {:passed, receipt} = ManagedValidation.run(settings, ctx.job)
    assert_received {:archived, %{input: exact, artifacts: observed}}
    parent = self()

    proxy =
      ledger_double(%{
        completed_receipt: fn {^exact, "after-miss", {:completed_receipt, ^observed}} ->
          send(parent, :read_receipt)
          :miss
        end,
        reserve: fn {^exact, "after-miss", {:reserve, ^observed}} ->
          send(parent, :reserved_with_current_artifact)
          ValidationLeases.reserve(settings.validation_leases, exact, "after-miss", observed)
        end
      })

    assert {:passed, ^receipt} = ManagedValidation.run(%{settings | validation_leases: proxy}, %{ctx.job | owner: "after-miss"})
    assert_received :read_receipt
    assert_received :reserved_with_current_artifact
    assert {:released, _} = capacity(ctx.capacity, "after-miss")
    assert File.ls!(staging) == []
    refute_received {:archived, _}
  end

  test "a differently spelled output does not satisfy the declared artifact", ctx do
    staging = private_sibling(ctx.dir, "export")
    program = ~s|BEGIN { print "bytes" > (ENVIRON["SYMPHONY_VALIDATION_OUTPUT_DIR"] "/bundle") }|
    launch = %{ctx.settings.launch | commands: %{"unit" => {ctx.bins["awk"], [program]}}}
    settings = Map.put(%{ctx.settings | launch: launch}, :artifact_cache, %{staging_root: staging, outputs: ["Bundle"]})

    assert {:hold, :receipt_unknown} = ManagedValidation.run(settings, ctx.job)
    assert {:active, _} = capacity(ctx.capacity, ctx.job.owner)
    assert [] = Path.wildcard(Path.join(ctx.dir, "*.{json,blob}"))
    refute_received {:archived, _}
  end

  test "Go suite executions share modules but have independent build and test caches", ctx do
    tools = private_sibling(ctx.dir, "go-tools")

    go_cache = {ctx.bins["awk"], [~s|BEGIN { print ENVIRON["GOCACHE"] }|]}
    modules = {ctx.bins["awk"], [~s|BEGIN { print ENVIRON["GOMODCACHE"] }|]}
    commands = %{"one" => go_cache, "two" => go_cache, "modules" => modules}
    launch = %{ctx.settings.launch | commands: commands, log_bytes: 1024}
    suites = Map.new(Map.keys(commands), &{&1, %{components: ["app"], kind: :deterministic}})
    settings = Map.merge(ctx.settings, %{launch: launch, suites: suites, tool_cache: %{kind: :go, root: tools}})
    job = ctx.job |> Map.delete(:suite) |> Map.put(:suites, ["one", "two", "modules"])

    assert {:passed, _} = ManagedValidation.run(settings, job)
    assert_received {:archived, %{evidence: %{suites: evidence}}}
    first = Map.new(evidence, &{&1.command_id, &1.output_sha256})
    assert [namespace] = File.ls!(tools)
    assert [] = File.ls!(Path.join(tools, namespace))
    assert first["modules"] == ValidationReuse.digest(Path.join([tools, namespace, "modules"]) <> "\n")
    refute first["one"] == first["two"]
    refute first["one"] == ValidationReuse.digest("\n")

    other = %{@candidate | head: String.duplicate("c", 40)}
    launch = %{launch | snapshot: fn _ -> {:ok, Map.put(other, :tracked_clean, true)} end}
    assert {:passed, _} = ManagedValidation.run(%{settings | launch: launch}, %{job | owner: "fresh-go", candidate: other})
    assert_received {:archived, %{evidence: %{suites: evidence}}}
    second = Map.new(evidence, &{&1.command_id, &1.output_sha256})
    assert first["modules"] == second["modules"]
    refute first["one"] == second["one"]
    refute first["two"] == second["two"]
    assert [^namespace] = File.ls!(tools)
    assert [] = File.ls!(Path.join(tools, namespace))
  end

  test "a cache directory setup error does not reserve or dispatch the exact validation", ctx do
    tools = private_sibling(ctx.dir, "tools")
    settings = Map.put(ctx.settings, :tool_cache, %{kind: :ccache, root: tools})

    assert {:passed, _} = ManagedValidation.run(settings, ctx.job)
    assert_received {:archived, _}
    [cache] = File.ls!(tools)
    path = Path.join(tools, cache)
    File.rm_rf!(path)
    File.write!(path, "namespace unavailable")

    other = %{@candidate | head: String.duplicate("c", 40)}
    launch = %{settings.launch | snapshot: fn _ -> {:ok, Map.put(other, :tracked_clean, true)} end}
    settings = %{settings | launch: launch}
    job = %{ctx.job | candidate: other, owner: "unavailable-cache"}
    assert {:hold, :cache_unavailable} = ManagedValidation.run(settings, job)
    assert {:released, _} = capacity(ctx.capacity, job.owner)
    refute_received {:archived, _}

    File.rm!(path)
    assert {:passed, _} = ManagedValidation.run(settings, %{job | owner: "recovered-cache"})
    assert_received {:archived, %{outcome: :passed}}
  end

  test "detects a physical overlap between a cache root and the checkout through an ancestor alias", ctx do
    aliased = ctx.dir <> "-alias"
    File.ln_s!(ctx.dir, aliased)
    on_exit(fn -> File.rm(aliased) end)

    nested = Path.join(ctx.settings.launch.checkout, "cache")
    File.mkdir!(nested)
    File.chmod!(nested, 0o700)
    root = Path.join([aliased, "checkout", "cache"])
    settings = Map.put(ctx.settings, :tool_cache, %{kind: :ccache, root: root})

    assert {:error, :invalid_cache_settings} = ManagedValidation.run(settings, ctx.job)
    assert capacity(ctx.capacity, ctx.job.owner) == nil
    refute_received {:archived, _}
  end

  defp attest(producer, key, artifacts) do
    data = :erlang.term_to_binary({key, artifacts}, [:deterministic])
    :crypto.mac(:hmac, :sha256, producer, data)
  end

  defp private_sibling(root, name) do
    path = root <> "-" <> name
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defmodule LedgerDouble do
    use GenServer

    def start_link(replies), do: GenServer.start_link(__MODULE__, replies)

    @impl true
    def init(replies), do: {:ok, replies}

    @impl true
    def handle_call({_, _, action} = request, _from, replies) do
      key = if is_tuple(action), do: elem(action, 0), else: action
      configured = Map.get(replies, key, {:error, :unexpected})
      reply = if is_function(configured, 1), do: configured.(request), else: configured
      {:reply, reply, replies}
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
