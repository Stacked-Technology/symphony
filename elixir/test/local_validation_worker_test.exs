defmodule SymphonyElixir.LocalValidationWorkerTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.LocalValidationWorker

  @candidate %{head: String.duplicate("a", 40), tree: String.duplicate("b", 40)}
  @snapshot Map.put(@candidate, :tracked_clean, true)

  setup do
    root = Path.join(System.tmp_dir!(), "local-validation-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    File.chmod!(root, 0o700)

    commands_dir = root <> "-commands"
    File.mkdir!(commands_dir)
    File.chmod!(commands_dir, 0o700)
    on_exit(fn -> File.rm_rf!(commands_dir) end)

    bins =
      Map.new(["printf", "false", "printenv", "sleep", "awk"], fn name ->
        path = Path.join(commands_dir, name)
        source = System.find_executable(name)

        case :os.type() do
          {:unix, :darwin} ->
            {name, source}

          _ ->
            File.cp!(source, path)
            File.chmod!(path, 0o700)
            {name, path}
        end
      end)

    runner = %{
      checkout: root,
      owner_uid: File.stat!(root).uid,
      commands: %{"ok" => {bins["printf"], ["%s", "local output"]}},
      snapshot: fn ^root -> {:ok, @snapshot} end,
      timeout_ms: 2_000,
      log_bytes: 1_000
    }

    %{plan: runner, root: root, bins: bins}
  end

  test "runs the pinned program and returns opaque evidence, never output", %{plan: plan} do
    assert {:ok, evidence} = LocalValidationWorker.run(plan, @candidate, "ok")

    assert evidence == %{
             candidate: @candidate,
             command_id: "ok",
             exit_code: 0,
             output_bytes: byte_size("local output"),
             output_sha256: Base.encode16(:crypto.hash(:sha256, "local output"), case: :lower)
           }
  end

  test "recognizes a definite nonzero exit only after verifying the exact checkout again", %{plan: plan, root: root, bins: bins} do
    owner = self()

    plan = %{
      plan
      | commands: %{"failed" => {bins["false"], []}},
        snapshot: fn ^root ->
          send(owner, :presence_checked)
          {:ok, @snapshot}
        end
    }

    assert {:failed, %{exit_code: 1}} = LocalValidationWorker.run(plan, @candidate, "failed")
    assert_received :presence_checked
    assert_received :presence_checked
  end

  test "only an exact terminal failure registers bounded private output and returns a generated reference", %{plan: plan, bins: bins} do
    parent = self()

    plan =
      Map.merge(plan, %{
        capture_log: fn key, evidence, bytes ->
          send(parent, {:private_capture, key, evidence, bytes})
          :ok
        end,
        commands: %{"failure" => {bins["awk"], [~s(BEGIN { print "fixture output"; exit 1 })]}}
      })

    assert {:failed, %{log_ref: key, candidate: @candidate, command_id: "failure"} = result} =
             LocalValidationWorker.run(plan, @candidate, "failure")

    assert_received {:private_capture, ^key, evidence, "fixture output\n"}
    assert Map.delete(result, :log_ref) == evidence
    refute Map.has_key?(result, :output)

    assert {:hold, :output_limit} = LocalValidationWorker.run(%{plan | log_bytes: 1}, @candidate, "failure")
    refute_received {:private_capture, _, _, _}

    unavailable = %{plan | capture_log: fn _, _, _ -> throw(:unavailable) end}
    assert {:failed, failed} = LocalValidationWorker.run(unavailable, @candidate, "failure")
    refute Map.has_key?(failed, :log_ref)

    slow_registration = %{plan | capture_log: fn _, _, _ -> Process.sleep(5_000) end}
    assert {:failed, slow} = LocalValidationWorker.run(slow_registration, @candidate, "failure")
    refute Map.has_key?(slow, :log_ref)
  end

  test "a capture process killed after termination leaves the verified test failure intact", %{plan: plan, bins: bins} do
    owner = self()

    capture = fn key, evidence, _bytes ->
      send(owner, {:capture_started, key, evidence})
      Process.exit(self(), :kill)
    end

    launch = %{plan | commands: %{"failure" => {bins["false"], []}}}
    launch = Map.put(launch, :capture_log, capture)

    assert {:failed, %{exit_code: 1, candidate: @candidate} = evidence} =
             LocalValidationWorker.run(launch, @candidate, "failure")

    assert_received {:capture_started, _key, ^evidence}
    refute Map.has_key?(evidence, :log_ref)
  end

  test "rejects malformed environment bindings before checking out or running the command", %{plan: plan} do
    launch = %{plan | snapshot: fn _ -> flunk("invalid environment must not reach execution") end}

    for bindings <- [:not_a_list, ["CCACHE_DIR=/tmp"], [{"CCACHE_DIR", "relative"}]] do
      assert LocalValidationWorker.run(launch, @candidate, "ok", bindings) == {:error, :unverified_launch_plan}
    end
  end

  test "isolates the child environment", %{plan: plan, bins: bins} do
    plan = %{plan | commands: %{"probe" => {bins["printenv"], ["HOME"]}}}
    assert {:ok, evidence} = LocalValidationWorker.run(plan, @candidate, "probe")

    assert evidence.output_sha256 ==
             Base.encode16(:crypto.hash(:sha256, "/dev/null\n"), case: :lower)
  end

  test "prevents commands outside the named allowlist and unsafe scope", %{plan: plan, root: root} do
    assert LocalValidationWorker.run(%{}, @candidate, "none") == {:error, :unverified_launch_plan}

    assert LocalValidationWorker.run(%{plan | checkout: "relative"}, @candidate, "ok") ==
             {:error, :unverified_launch_plan}

    assert LocalValidationWorker.run(%{plan | owner_uid: plan.owner_uid + 1}, @candidate, "ok") ==
             {:error, :unverified_launch_plan}

    assert LocalValidationWorker.run(plan, %{@candidate | tree: "HEAD"}, "ok") ==
             {:error, :unverified_launch_plan}

    assert LocalValidationWorker.run(plan, @candidate, "not_registered") == {:error, :unverified_launch_plan}

    for pinned <- [{"/bin/sh", []}, {root <> "/trusted", []}, {"/does/not/exist", []}, {"/usr/bin/printf", ["\0"]}] do
      assert LocalValidationWorker.run(%{plan | commands: %{"bad" => pinned}}, @candidate, "bad") ==
               {:error, :unverified_launch_plan}
    end

    File.chmod!(root, 0o777)
    assert LocalValidationWorker.run(plan, @candidate, "ok") == {:error, :unverified_launch_plan}
  end

  test "fails closed on unverified checkout before or after execution", %{plan: plan} do
    state = start_supervised!({Agent, fn -> 0 end})
    dirty = Map.put(@snapshot, :tracked_clean, false)
    changed = %{@snapshot | head: @candidate.tree}

    assert LocalValidationWorker.run(%{plan | snapshot: fn _ -> {:ok, dirty} end}, @candidate, "ok") ==
             {:hold, :checkout_unverified}

    drift = fn _ ->
      Agent.get_and_update(state, fn n ->
        {{:ok, if(n == 0, do: @snapshot, else: changed)}, n + 1}
      end)
    end

    assert LocalValidationWorker.run(%{plan | snapshot: drift}, @candidate, "ok") == {:hold, :checkout_unverified}
  end

  test "holds when the vetted executable cannot launch", %{plan: plan, root: root} do
    path = root <> "-unloadable"
    on_exit(fn -> File.rm(path) end)
    File.write!(path, "#!/no/such/interpreter\n")
    File.chmod!(path, 0o700)

    assert LocalValidationWorker.run(%{plan | commands: %{"missing" => {path, []}}}, @candidate, "missing") ==
             {:hold, :execution_unknown}
  end

  test "holds on deadline, oversized output and unavailable execution", %{plan: plan, bins: bins} do
    assert LocalValidationWorker.run(%{plan | log_bytes: 3}, @candidate, "ok") == {:hold, :output_limit}
    slow = %{plan | commands: %{"wait" => {bins["sleep"], ["1"]}}, timeout_ms: 50}
    assert LocalValidationWorker.run(slow, @candidate, "wait") == {:hold, :deadline}

    assert LocalValidationWorker.run(%{plan | snapshot: fn _ -> exit(:normal) end}, @candidate, "ok") ==
             {:hold, :execution_unknown}
  end
end
