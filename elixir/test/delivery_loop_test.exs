defmodule SymphonyElixir.DeliveryLoopTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{BatchCandidate, DeliveryBoot, DeliveryLoop}

  @scope %{repository: "example/project", target: "integration"}
  @base String.duplicate("a", 40)
  @first String.duplicate("b", 40)
  @second String.duplicate("c", 40)
  @third String.duplicate("d", 40)
  @identity %{name: "Fixture", email: "fixture@example.invalid", timestamp: 1_800_000_000}
  @window %{
    max_wait_ms: 120_000,
    budget: 20,
    default_cost: %{validation: 2, conflict: 4},
    component_costs: %{}
  }

  test "only an explicitly enabled opt-in mode starts a child" do
    Process.flag(:trap_exit, true)
    assert :ignore = DeliveryLoop.start_link(settings: %{mode: :batch_pr, scope: @scope})
    assert :ignore = DeliveryLoop.start_link(enabled: true, settings: %{mode: :traditional_pr, scope: @scope})
    assert :ignore = DeliveryLoop.start_link(enabled: true)
    assert {:error, :invalid_delivery_loop_options} = DeliveryLoop.start_link(opts(:invalid, interval_ms: 0))
    assert {:error, :invalid_delivery_loop_options} = DeliveryLoop.start_link(opts(:bad_clock, clock: :invalid))
  end

  test "allows only a single owner for the exact configured scope" do
    options = opts(:single)
    pid = start_supervised!({DeliveryLoop, options})

    assert {:error, {:already_started, ^pid}} = DeliveryLoop.start_link(options)
    assert_receive {:timer, ^pid, {:delivery_tick, _}, 0, _}
  end

  test "serializes work, pauses after drain and stops without interrupting a tick" do
    test = self()

    pid =
      start_supervised!(
        {DeliveryLoop,
         opts(:drain,
           load: fn _, _ ->
             send(test, {:started, self()})

             receive do
               :done -> {:error, :wait}
             end
           end
         )}
      )

    assert_receive {:timer, ^pid, {:delivery_tick, _} = start, 0, _}
    send(pid, start)
    assert_receive {:started, worker}
    assert_receive {:timer, ^pid, {:delivery_timeout, _}, 20, deadline}
    assert %{paused: false, in_flight: true} = DeliveryLoop.status(pid)
    assert :ok = DeliveryLoop.resume(pid)
    send(pid, start)
    refute_receive {:started, _}, 10
    assert {:error, :in_flight} = DeliveryLoop.stop(pid)
    assert %{paused: true, in_flight: true} = DeliveryLoop.status(pid)
    send(worker, :done)
    assert_receive {:cancelled, ^deadline}
    assert %{paused: true, in_flight: false, last_result: {:held, :state_unavailable}} = DeliveryLoop.status(pid)
    refute_receive {:timer, ^pid, {:delivery_tick, _}, _, _}, 10
    assert :ok = DeliveryLoop.stop(pid)
    refute_receive {:timer, _, {:delivery_tick, _}, 0, _}, 10
  end

  test "reports the guard refusal once and continues checking the durable state" do
    parent = self()
    result = {:held, {:launcher_unverified, :launcher_guard_rejected}}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        pid =
          start_supervised!(
            {DeliveryLoop,
             opts(:launcher,
               load: fn _, _ ->
                 send(parent, :load_checked)
                 {:error, {:launcher_unverified, :launcher_guard_rejected}}
               end
             )}
          )

        assert_receive {:timer, ^pid, {:delivery_tick, _} = first, 0, _}
        send(pid, first)
        assert_receive :load_checked
        assert_receive {:timer, ^pid, {:delivery_tick, _} = second, 30, _}
        assert %{paused: false, last_result: ^result} = DeliveryLoop.status(pid)
        send(pid, second)
        assert_receive :load_checked
        assert_receive {:timer, ^pid, {:delivery_tick, _}, 30, _}
      end)

    assert length(Regex.scan(~r/Delivery held by launcher verification/, log)) == 1
    assert log =~ "security guard refused the delivery helper"
  end

  for {reason, expected} <- [
        launcher_missing: "configured delivery helper is missing",
        launcher_not_regular: "configured delivery helper is not a regular file",
        launcher_wrong_owner: "configured delivery helper has the wrong owner",
        launcher_unsafe_mode: "configured delivery helper is not executable or is writable by others",
        launcher_check_failed: "could not verify the configured delivery helper"
      ] do
    test "reports #{reason} without raw launcher details" do
      reason = unquote(reason)
      result = {:held, {:launcher_unverified, reason}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          pid = start_supervised!({DeliveryLoop, opts(reason, load: fn _, _ -> {:error, elem(result, 1)} end)})
          assert_receive {:timer, ^pid, {:delivery_tick, _} = tick, 0, _}
          send(pid, tick)
          assert_receive {:timer, ^pid, {:delivery_tick, _}, 30, _}
          assert %{last_result: ^result} = DeliveryLoop.status(pid)
        end)

      assert log =~ unquote(expected)
    end
  end

  test "cancels a pending tick and uses a new token after resuming" do
    pid = start_supervised!({DeliveryLoop, opts(:resume)})
    assert_receive {:timer, ^pid, {:delivery_tick, _} = start, 0, timer}
    assert :ok = DeliveryLoop.pause(pid)
    assert_receive {:cancelled, ^timer}
    send(pid, start)
    assert %{paused: true, in_flight: false} = DeliveryLoop.status(pid)
    assert :ok = DeliveryLoop.resume(pid)
    assert_receive {:timer, ^pid, {:delivery_tick, _} = next, 0, _}
    refute start == next
    send(pid, next)
    assert_receive {:timer, ^pid, {:delivery_timeout, _}, 20, _}
    assert_receive {:timer, ^pid, {:delivery_tick, _}, 30, _}
    assert %{paused: false, in_flight: false, last_result: {:held, :state_unavailable}} = DeliveryLoop.status(pid)
  end

  test "timeout and crash wait for worker death, then begin a fresh durable-state lookup" do
    test = self()

    pid =
      start_supervised!(
        {DeliveryLoop,
         opts(:timeout,
           load: fn _, _ ->
             send(test, {:started, self()})

             receive do
               :crash -> exit(:worker_failed)
             end
           end
         )}
      )

    assert_receive {:timer, ^pid, {:delivery_tick, _} = start, 0, _}
    send(pid, start)
    assert_receive {:started, worker}
    monitor = Process.monitor(worker)
    assert_receive {:timer, ^pid, {:delivery_timeout, _} = deadline, 20, _}
    send(pid, deadline)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert_receive {:timer, ^pid, {:delivery_tick, _} = next, 30, _}
    assert %{in_flight: false, last_result: {:held, :tick_timed_out}} = DeliveryLoop.status(pid)
    send(pid, next)
    assert_receive {:started, next_worker}
    refute next_worker == worker
    send(next_worker, :crash)
    assert_receive {:timer, ^pid, {:delivery_tick, _}, 30, _}
    assert %{in_flight: false, last_result: {:held, :tick_failed}} = DeliveryLoop.status(pid)
  end

  test "supervisor shutdown kills an active tick without starting another" do
    test = self()

    pid =
      start_supervised!(
        {DeliveryLoop,
         opts(:shutdown,
           load: fn _, _ ->
             send(test, {:started, self()})
             Process.sleep(:infinity)
           end
         )}
      )

    assert_receive {:timer, ^pid, {:delivery_tick, _} = start, 0, _}
    send(pid, start)
    assert_receive {:started, worker}
    monitor = Process.monitor(worker)
    assert :ok = stop_supervised(DeliveryLoop)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    refute_receive {:timer, ^pid, {:delivery_tick, _}, _, _}, 10
  end

  test "polls the queue deadline even when the runner has no free slot" do
    now = System.monotonic_time(:millisecond)
    change = change("a", @first, now, 1)
    unavailable = %{inventory([change]) | available_slots: 0}
    queue = start_queue({:ready, unavailable})
    adapters = Map.put(queued_adapters(queue), :integration_window, @window)

    {pid, tick} = start_schedule(:deadline, adapters, interval_ms: 600_000)
    assert {next, delay, {:waiting, {:until_ms, deadline}}} = run_tick(pid, tick)
    assert deadline == now + @window.max_wait_ms
    assert delay in 1..@window.max_wait_ms

    expired = %{change | queued_at_ms: now - @window.max_wait_ms}
    replace_queue(queue, {:ready, %{unavailable | eligible: [expired]}})
    assert {next, 600_000, {:waiting, :no_slots}} = run_tick(pid, next)
    refute_received {:prepare, _, _}

    replace_queue(queue, {:ready, inventory([expired])})
    assert {_next, 600_000, {:held, :candidate_unverified}} = run_tick(pid, next)
    assert_received {:prepare, @base, [@first]}
  end

  test "a poll during the window starts an urgent dependency prefix immediately" do
    now = System.monotonic_time(:millisecond)
    a = change("a", @first, now, 1)
    b = %{change("b", @second, now, 8) | dependencies: ["a"]}
    c = change("c", @third, now, 0)
    queue = start_queue({:ready, inventory([b, c, a])})
    receiver = self()
    adapters = queued_adapters(queue)

    configured =
      Map.merge(adapters, %{
        integration_window: @window,
        load: fn scope, limit ->
          ready = adapters.load.(scope, limit)
          send(receiver, {:loaded, ready})
          ready
        end
      })

    options =
      opts(:urgent, adapters: configured, timeout_ms: 2_000)
      |> Keyword.delete(:clock)
      |> Keyword.update!(:settings, &%{&1 | batch_size: 4})

    assert {:ok, [child]} = DeliveryBoot.child_specs([options])
    pid = start_supervised!(child)
    assert_receive {:loaded, {:ready, _}}, 1_000
    assert_receive {:loaded, {:ready, _}}, 1_000
    refute_received {:prepare, _, _}

    replace_queue(queue, {:ready, inventory([%{b | urgent: true}, c, a])})
    assert_receive {:prepare, @base, [@first, @second]}, 1_000
    assert :ok = DeliveryLoop.pause(pid)
    refute_received {:prepare, @base, [@first, @second, @third]}
  end

  test "caps the batch by cost before the queue deadline" do
    now = System.monotonic_time(:millisecond)
    a = change("a", @first, now, 2)
    b = change("b", @second, now, 1)
    c = change("c", @third, now, 0)
    queue = start_queue({:ready, inventory([a, b, c])})
    adapters = Map.put(queued_adapters(queue), :integration_window, %{@window | budget: 6})

    {pid, tick} = start_schedule(:cost, adapters)
    assert {_next, 30, {:held, :candidate_unverified}} = run_tick(pid, tick)
    assert_received {:prepare, @base, [@first, @second]}
  end

  @tag :tmp_dir
  test "checks one projected Git candidate then validates anew on the landed merge commit", %{tmp_dir: dir} do
    git(dir, ["init", "-b", "target"])
    git(dir, ["commit", "--allow-empty", "-m", "Base"])
    actual = git_snapshot(dir, "refs/heads/target")
    git(dir, ["switch", "--detach", actual.head])
    first = commit_file(dir, "first")
    {:ok, predecessor} = BatchCandidate.prepare(dir, actual.head, [first.head], @identity)
    projected = Map.take(predecessor, [:head, :tree])
    git(dir, ["switch", "--detach", actual.head])
    next_change = commit_file(dir, "second")
    {:ok, original_next} = BatchCandidate.prepare(dir, actual.head, [next_change.head], @identity)

    assert {:ok, %{candidate: expected, rebased: [%{commit: projected_commit}]}} =
             BatchCandidate.rebase(dir, original_next, projected.head, @identity)

    change = change("next", projected_commit, System.monotonic_time(:millisecond), 0)
    summary = speculative_inventory(actual, projected, change)
    queue = start_queue({:speculative, %{summary | base_tree: actual.tree}})
    receiver = self()

    adapters =
      queue
      |> queued_adapters(&BatchCandidate.prepare(dir, &1, &2, @identity))
      |> Map.merge(%{
        load: fn _, 128 -> load_git_queue(queue, dir) end,
        validate_speculative: fn scope, candidate ->
          send(receiver, {:speculative_check, candidate, git(dir, ["show", candidate.head <> ":second"])})
          {:ok, receipt(scope, candidate, "speculative")}
        end,
        validate: fn scope, candidate ->
          send(receiver, {:normal_check, candidate})
          {:ok, receipt(scope, candidate, "normal")}
        end,
        claim: fn _, intent ->
          send(receiver, {:claim, intent})
          :claimed
        end,
        publish: fn _, intent ->
          assert git_snapshot(dir, "refs/heads/target").head == intent.candidate.base
          send(receiver, {:publish, intent})
          {:accepted, "fixture-pr"}
        end,
        finish: fn _, _, {:accepted, "fixture-pr"} -> :ok end
      })

    {pid, tick} = start_schedule(:speculative, adapters)
    assert {next, _, {:held, :speculation_unverified}} = run_tick(pid, tick)
    refute_received {:prepare, _, _}

    replace_queue(queue, {:speculative, summary})
    assert {next, _, :speculative_validation_passed} = run_tick(pid, next)
    assert_received {:prepare, base, [commit]}
    assert base == projected.head
    assert commit == projected_commit
    assert_received {:speculative_check, ^expected, "second"}
    assert git_snapshot(dir, "refs/heads/target") == actual

    assert {next, _, {:waiting, :predecessor}} = run_tick(pid, next)
    refute_received {:prepare, _, _}
    refute_received {:speculative_check, _, _}
    refute_received {:normal_check, _}
    refute_received {:claim, _}
    refute_received {:publish, _}

    landed = git(dir, ["commit-tree", projected.tree, "-p", actual.head, "-p", projected.head, "-m", "Merge predecessor"])
    git(dir, ["update-ref", "refs/heads/target", landed, actual.head])
    assert {next, _, {:held, :speculation_unverified}} = run_tick(pid, next)
    refute_received {:prepare, _, _}

    assert {:ok, %{candidate: normal, rebased: [%{commit: rebased_commit}]}} =
             BatchCandidate.rebase(dir, expected, landed, @identity)

    assert normal.base == landed and normal.head != expected.head and normal.tree == expected.tree
    replace_queue(queue, {:ready, inventory([%{change | commit: rebased_commit}])})
    assert {_next, _, {:published, "fixture-pr"}} = run_tick(pid, next)
    assert_received {:normal_check, ^normal}
    assert_received {:claim, %{candidate: ^normal, validation_key: "normal"} = intent}
    assert_received {:publish, ^intent}
    refute_received {:speculative_check, _, _}
  end

  test "a speculative validation timeout does not repeat the attempt for the same predecessor" do
    actual = %{head: @base, tree: @first}
    projected = %{head: @second, tree: @third}
    change = change("next", @third, System.monotonic_time(:millisecond), 0)
    queue = start_queue({:speculative, speculative_inventory(actual, projected, change)})
    receiver = self()

    adapters =
      queue
      |> queued_adapters(fn base, changes -> {:ok, %{base: base, head: @first, tree: @third, changesets: changes}} end)
      |> Map.put(:validate_speculative, fn _, candidate ->
        send(receiver, {:speculative_check, candidate, self()})
        Process.sleep(:infinity)
      end)

    {pid, tick} = start_schedule(:speculative_timeout, adapters)
    send(pid, tick)
    assert_receive {:speculative_check, _, worker}
    assert_receive {:timer, ^pid, {:delivery_timeout, _} = deadline, 20, _}
    monitor = Process.monitor(worker)
    send(pid, deadline)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert_receive {:timer, ^pid, {:delivery_tick, _} = next, 30, _}
    assert %{last_result: {:held, :tick_timed_out}} = DeliveryLoop.status(pid)
    assert_received {:prepare, @second, [@third]}

    assert {_next, 30, {:waiting, :predecessor}} = run_tick(pid, next)
    refute_received {:prepare, _, _}
    refute_received {:speculative_check, _, _}
  end

  defp start_schedule(suffix, adapters, options \\ []) do
    options =
      suffix
      |> opts([adapters: adapters] ++ options)
      |> Keyword.update!(:settings, &%{&1 | batch_size: 4})

    pid = start_supervised!({DeliveryLoop, options})
    assert_receive {:timer, ^pid, {:delivery_tick, _} = tick, 0, _}
    {pid, tick}
  end

  defp run_tick(pid, tick) do
    send(pid, tick)
    assert_receive {:timer, ^pid, {:delivery_tick, _} = next, delay, _}, 2_000
    {next, delay, DeliveryLoop.status(pid).last_result}
  end

  defp start_queue(result), do: start_supervised!({Agent, fn -> result end})
  defp replace_queue(queue, result), do: Agent.update(queue, fn _ -> result end)

  defp queued_adapters(queue, prepare \\ fn _, _ -> {:error, :fixture_stop} end) do
    receiver = self()

    opts(:fixture)[:adapters]
    |> Map.merge(%{
      load: fn _, 128 -> Agent.get(queue, & &1) end,
      prepare: fn _, base, commits ->
        send(receiver, {:prepare, base, commits})
        prepare.(base, commits)
      end
    })
  end

  defp inventory(changes) do
    %{base: @base, eligible: changes, completed: MapSet.new(), available_slots: 1}
  end

  defp speculative_inventory(actual, projected, change) do
    Map.merge(inventory([change]), %{
      base: projected.head,
      base_tree: projected.tree,
      actual_base: actual,
      predecessor: %{base: actual, candidate: projected},
      completed: MapSet.new(["previous"])
    })
  end

  defp change(id, commit, queued_at_ms, priority) do
    %{
      id: id,
      commit: commit,
      paths: [id],
      dependencies: [],
      priority: priority,
      queued_at_ms: queued_at_ms,
      urgent: false,
      components: ["app"]
    }
  end

  defp receipt(scope, candidate, key) do
    %{snapshot: Map.merge(scope, Map.take(candidate, [:base, :head, :tree])), outcome: :passed, key: key}
  end

  defp load_git_queue(queue, dir) do
    live = git_snapshot(dir, "refs/heads/target")

    case Agent.get(queue, & &1) do
      {:speculative, summary} -> {:speculative, %{summary | actual_base: live}}
      {:ready, summary} -> {:ready, %{summary | base: live.head, completed: MapSet.new(["previous"])}}
    end
  end

  defp commit_file(dir, name) do
    File.write!(Path.join(dir, name), name)
    git(dir, ["add", name])
    git(dir, ["commit", "-m", "Add #{name}"])
    git_snapshot(dir, "HEAD")
  end

  defp git_snapshot(dir, ref) do
    %{head: git(dir, ["rev-parse", ref]), tree: git(dir, ["rev-parse", ref <> "^{tree}"])}
  end

  defp git(dir, args) do
    config = ["-C", dir, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]

    env =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "GIT_"))
      |> Map.new(&{&1, nil})
      |> Map.merge(%{"GIT_CONFIG_NOSYSTEM" => "1", "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_ALLOW_PROTOCOL" => ""})

    assert {output, 0} = System.cmd("git", config ++ args, env: env, stderr_to_stdout: true)
    String.trim(output)
  end

  defp opts(suffix, overrides \\ []) do
    test = self()

    clock = {
      fn pid, event, delay ->
        timer = make_ref()
        send(test, {:timer, pid, event, delay, timer})
        timer
      end,
      fn timer -> send(test, {:cancelled, timer}) end
    }

    settings = %{mode: :batch_pr, scope: %{@scope | target: "integration-#{suffix}"}, batch_size: 1}

    adapters = %{
      load: Keyword.get(overrides, :load, fn _, _ -> {:error, :unavailable} end),
      prepare: fn _, _, _ -> raise "unexpected prepare" end,
      validate: fn _, _ -> raise "unexpected validation" end,
      record_failures: fn _, _, _ -> raise "unexpected failure" end,
      claim: fn _, _ -> raise "unexpected claim" end,
      publish: fn _, _ -> raise "unexpected publication" end,
      reconcile: fn _, _ -> raise "unexpected reconciliation" end,
      finish: fn _, _, _ -> raise "unexpected completion" end
    }

    Keyword.merge(
      [enabled: true, settings: settings, adapters: adapters, clock: clock, interval_ms: 30, timeout_ms: 20],
      Keyword.delete(overrides, :load)
    )
  end
end
