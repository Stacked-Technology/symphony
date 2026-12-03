defmodule SymphonyElixir.DeliveryLoopTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.DeliveryLoop

  @scope %{repository: "example/project", target: "integration"}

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
