defmodule SymphonyElixir.DeliveryLoop do
  @moduledoc """
  Opt-in supervisor child for single-owner delivery ticks.

  The timer starts one monitored tick at a time and does not queue missed
  intervals. An adaptive window can bring the next poll forward to the
  queue deadline. Pause drains an in-flight tick and stops admitting new
  ones. Stop refuses until that drain is complete. If a tick dies or times
  out, the next tick uses the adapter's durable state. A speculative attempt
  is marked before it starts so the loop does not repeat it for the same
  in-flight predecessor, even if the tick dies.

  This local driver is not a distributed lease. The persistent store must
  enforce one active publication intent per repository and target even
  across nodes or service restarts.
  """

  use GenServer, restart: :transient

  require Logger

  alias SymphonyElixir.DeliveryCycle

  @type timer :: {reference(), reference()}
  @type clock :: {(pid(), term(), non_neg_integer() -> reference()), (reference() -> term())}

  defguardp scope?(repo, target) when is_binary(repo) and is_binary(target) and repo != "" and target != ""

  @doc "Start a supervised driver only when explicitly enabled for an opt-in mode."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    settings = Keyword.get(opts, :settings)

    case {Keyword.get(opts, :enabled, false), settings} do
      {true, %{mode: mode, scope: %{repository: repo, target: target}}}
      when mode in [:batch_pr, :local_first] and scope?(repo, target) ->
        GenServer.start_link(__MODULE__, opts, name: {:global, {__MODULE__, repo, target}})

      _ ->
        :ignore
    end
  end

  @doc "Pause admission of new ticks without interrupting current work."
  @spec pause(GenServer.server()) :: :ok
  def pause(server), do: GenServer.call(server, :pause)

  @doc "Resume scheduling, beginning with a tick against durable state."
  @spec resume(GenServer.server()) :: :ok
  def resume(server), do: GenServer.call(server, :resume)

  @doc "Report whether a tick is active and the outcome of the last completed tick."
  @spec status(GenServer.server()) :: %{paused: boolean(), in_flight: boolean(), last_result: term()}
  def status(server), do: GenServer.call(server, :status)

  @doc "Stop an idle driver, or pause it and return in-flight until it drains."
  @spec stop(GenServer.server()) :: :ok | {:error, :in_flight}
  def stop(server), do: GenServer.call(server, :stop)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, 5_000)
    deadline = Keyword.get(opts, :timeout_ms, 30_000)
    clock = Keyword.get(opts, :clock, {&Process.send_after/3, &Process.cancel_timer/1})

    with true <- interval in 1..600_000 and deadline in 1..300_000 and valid_clock?(clock),
         {:ok, adapters} when is_map(adapters) <- Keyword.fetch(opts, :adapters) do
      Process.flag(:trap_exit, true)

      state = %{
        settings: Keyword.fetch!(opts, :settings),
        adapters: adapters,
        interval: interval,
        deadline: deadline,
        clock: clock,
        paused: false,
        next: nil,
        worker: nil,
        last_speculation: nil,
        last_result: nil
      }

      {:ok, schedule(state, 0)}
    else
      _ -> {:stop, :invalid_delivery_loop_options}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    reply = %{paused: state.paused, in_flight: state.worker != nil, last_result: state.last_result}
    {:reply, reply, state}
  end

  def handle_call(:pause, _from, state), do: {:reply, :ok, paused(state)}

  def handle_call(:resume, _from, %{paused: true} = state) do
    {:reply, :ok, schedule(%{state | paused: false}, 0)}
  end

  def handle_call(:resume, _from, state), do: {:reply, :ok, state}

  def handle_call(:stop, _from, %{worker: nil} = state), do: {:stop, :normal, :ok, paused(state)}

  def handle_call(:stop, _from, state), do: {:reply, {:error, :in_flight}, paused(state)}

  def handle_call({:admit_speculation, proof}, {pid, _}, %{worker: %{pid: pid, outcome: :no_result}} = state)
      when proof != state.last_speculation do
    {:reply, true, %{state | last_speculation: proof}}
  end

  def handle_call({:admit_speculation, _}, _from, state), do: {:reply, false, state}

  @impl true
  def handle_info({:delivery_tick, token}, %{next: {token, _}, worker: nil, paused: false} = state) do
    parent = self()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          admit = fn
            {:skip_projection, predecessor} -> attempted?(state.last_speculation, predecessor)
            proof -> GenServer.call(parent, {:admit_speculation, proof})
          end

          result = DeliveryCycle.tick(state.settings, state.adapters, admit)
          send(parent, {:delivery_result, self(), result})
        end,
        [:link, :monitor]
      )

    timer = arm(state.clock, :delivery_timeout, state.deadline)
    worker = %{pid: pid, monitor: monitor, timer: timer, outcome: :no_result}
    {:noreply, %{state | next: nil, worker: worker}}
  end

  def handle_info({:delivery_result, pid, result}, %{worker: %{pid: pid, outcome: :no_result} = worker} = state) do
    {:noreply, %{state | worker: %{worker | outcome: {:result, result}}}}
  end

  def handle_info({:delivery_timeout, token}, %{worker: %{timer: {token, _}, outcome: :no_result} = worker} = state) do
    Process.exit(worker.pid, :kill)
    {:noreply, %{state | worker: %{worker | outcome: :timed_out}}}
  end

  def handle_info({:DOWN, monitor, :process, pid, reason}, %{worker: %{monitor: monitor, pid: pid} = worker} = state) do
    cancel(state.clock, worker.timer)
    result = outcome(worker.outcome, reason)
    report_launcher_hold(state.last_result, result)
    {:noreply, schedule(%{state | worker: nil, last_result: result}, next_delay(result, state.interval))}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cancel(state.clock, state.next)

    if state.worker do
      cancel(state.clock, state.worker.timer)
      Process.exit(state.worker.pid, :kill)
    end

    :ok
  end

  defp attempted?(%{actual_base: %{head: base}, target: %{head: head, tree: tree}}, %{base: base, head: head, tree: tree}), do: true
  defp attempted?(_, _), do: false

  defp outcome({:result, result}, :normal), do: result
  defp outcome(:timed_out, _), do: {:held, :tick_timed_out}
  defp outcome(_, _), do: {:held, :tick_failed}

  defp report_launcher_hold(previous, {:held, {:launcher_unverified, reason}} = result)
       when previous != result do
    explanation =
      case reason do
        :launcher_missing -> "configured delivery helper is missing"
        :launcher_not_regular -> "configured delivery helper is not a regular file"
        :launcher_wrong_owner -> "configured delivery helper has the wrong owner"
        :launcher_unsafe_mode -> "configured delivery helper is not executable or is writable by others"
        :launcher_guard_rejected -> "the operator's security guard refused the delivery helper; check its installation and permissions"
        :launcher_check_failed -> "could not verify the configured delivery helper"
      end

    Logger.warning("Delivery held by launcher verification: " <> explanation)
  end

  defp report_launcher_hold(_, _), do: :ok

  defp next_delay({:waiting, {:until_ms, deadline}}, interval) do
    remaining = deadline - System.monotonic_time(:millisecond)
    min(interval, max(remaining, 0))
  end

  defp next_delay(_result, interval), do: interval

  defp paused(state) do
    cancel(state.clock, state.next)
    %{state | paused: true, next: nil}
  end

  defp schedule(%{paused: false, worker: nil, next: nil} = state, delay) do
    %{state | next: arm(state.clock, :delivery_tick, delay)}
  end

  defp schedule(state, _delay), do: state

  @spec arm(clock(), atom(), non_neg_integer()) :: timer()
  defp arm({send_after, _}, tag, delay) do
    token = make_ref()
    {token, send_after.(self(), {tag, token}, delay)}
  end

  defp cancel(_clock, nil), do: :ok
  defp cancel({_, cancel_timer}, {_token, timer}), do: cancel_timer.(timer)

  defp valid_clock?({send_after, cancel_timer}), do: is_function(send_after, 3) and is_function(cancel_timer, 1)
  defp valid_clock?(_), do: false
end
