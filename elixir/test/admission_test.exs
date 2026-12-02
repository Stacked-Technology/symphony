defmodule SymphonyElixir.AdmissionTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Admission

  defmodule FixtureProvider do
    @behaviour Admission.Provider

    @impl true
    def qualify(candidate), do: call(:qualify, candidate.head, :waiting)

    @impl true
    def dispatch(key, candidate) do
      case call(:dispatch, {key, candidate.head}, :unknown) do
        :disconnect -> exit(:fixture_disconnect_after_trigger)
        result -> result
      end
    end

    @impl true
    def observe(key, candidate), do: call(:observe, {key, candidate.head}, :unknown)

    defp call(mode, key, default) do
      Agent.get_and_update(__MODULE__, fn state ->
        send(state.test, {mode, key})
        {Map.get(state, {mode, key}, default), state}
      end)
    end
  end

  setup do
    test = self()
    path = Path.join(System.tmp_dir!(), "admission-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))
    on_exit(fn -> File.rm(path) end)
    start = {Agent, :start_link, [fn -> %{test: test} end, [name: FixtureProvider]]}
    start_supervised!(%{id: FixtureProvider, start: start})
    opts = [path: path, provider: FixtureProvider, interval_ms: 60_000]
    start_supervised!({Admission, opts})
    %{opts: opts}
  end

  test "a pending candidate starts no validation and duplicate submissions are idempotent" do
    a = candidate("1")
    assert {:ok, key} = Admission.submit(a)
    assert {:ok, ^key} = Admission.submit(a)
    assert :ok = Admission.reconcile()
    assert Admission.status(key) == :waiting
    refute_received {:dispatch, _}

    set(:qualify, a.head, :ready)
    set(:dispatch, {key, a.head}, {:accepted, "attempt-1"})
    assert :ok = Admission.reconcile()
    assert_received {:dispatch, {^key, _}}
    refute_received {:dispatch, _}
    assert Admission.status(key) == {:active, "attempt-1"}
  end

  test "leases are scoped to the repository and target, and advance to the next candidate after exact completion" do
    a = candidate("1")
    b = candidate("2")
    c = %{candidate("3") | target: "development"}
    a_key = submit_ready(a)
    b_key = submit_ready(b)
    c_key = submit_ready(c)
    Admission.reconcile()
    assert_received {:dispatch, {^a_key, _}}
    assert_received {:dispatch, {^c_key, _}}
    refute_received {:dispatch, {^b_key, _}}

    exact = receipt(a_key, a)
    set(:observe, {a_key, a.head}, {:finished, exact})
    Admission.reconcile()
    assert Admission.status(a_key) == {:passed, exact}
    Admission.reconcile()
    assert_received {:dispatch, {^b_key, _}}
    refute_received {:dispatch, _}
  end

  test "stale and rejected queued candidates never dispatch" do
    for state <- [:stale, :rejected] do
      a = %{candidate("1") | target: Atom.to_string(state)}
      {:ok, key} = Admission.submit(a)
      set(:qualify, a.head, state)
      Admission.reconcile()
      assert Admission.status(key) == state
      refute_received {:dispatch, _}
    end
  end

  test "restart reconciles a durable uncertain intent without dispatching again", %{opts: opts} do
    a = candidate("1")
    {:ok, key} = Admission.submit(a)
    set(:qualify, a.head, :ready)
    Admission.reconcile()
    assert_received {:dispatch, {^key, _}}
    assert Admission.status(key) == :intent
    assert :ok = stop_supervised(Admission)
    start_supervised!({Admission, opts})
    assert Admission.status(key) == :intent
    assert {:ok, ^key} = Admission.submit(a)
    Admission.reconcile()
    refute_received {:dispatch, _}

    set(:observe, {key, a.head}, {:running, "attempt-1"})
    Admission.reconcile()
    assert Admission.status(key) == {:active, "attempt-1"}
    refute_received {:dispatch, _}
    set(:observe, {key, a.head}, :missing)
    Admission.reconcile()
    refute_received {:dispatch, _}
  end

  @tag capture_log: true
  test "a crash after the trigger leaves a durable lease that recovers the existing provider attempt", %{opts: opts} do
    assert :ok = stop_supervised(Admission)
    start_supervised!({Admission, opts}, restart: :temporary)
    a = candidate("1")
    key = submit_ready(a)
    set(:dispatch, {key, a.head}, :disconnect)
    assert catch_exit(Admission.reconcile())
    assert_received {:dispatch, {^key, _}}

    set(:observe, {key, a.head}, {:finished, receipt(key, a)})
    start_supervised!({Admission, opts})
    assert Admission.status(key) == :intent
    Admission.reconcile()
    assert Admission.status(key) == {:passed, receipt(key, a)}
    refute_received {:dispatch, _}
  end

  test "only authoritative missing evidence permits retry of an unchanged intent key" do
    a = candidate("1")
    {:ok, key} = Admission.submit(a)
    set(:qualify, a.head, :ready)
    Admission.reconcile()
    assert_received {:dispatch, {^key, _}}

    set(:observe, {key, a.head}, :missing)
    set(:qualify, a.head, :waiting)
    Admission.reconcile()
    refute_received {:dispatch, _}

    set(:qualify, a.head, :ready)
    set(:dispatch, {key, a.head}, {:accepted, "attempt-1"})
    Admission.reconcile()
    assert_received {:dispatch, {^key, _}}
    assert Admission.status(key) == {:active, "attempt-1"}
  end

  test "wrong attempt, candidate or key cannot mint evidence, and a stale base invalidates even a matching receipt" do
    a = candidate("1")
    key = submit_ready(a)
    Admission.reconcile()

    for wrong <- [
          %{receipt(key, a) | key: "other"},
          %{receipt(key, a) | candidate: candidate("2")},
          %{receipt(key, a) | attempt: "older-attempt"}
        ] do
      set(:observe, {key, a.head}, {:finished, wrong})
      Admission.reconcile()
      assert Admission.status(key) == {:active, "attempt-1"}
    end

    set(:observe, {key, a.head}, {:finished, receipt(key, a)})
    set(:qualify, a.head, :stale)
    Admission.reconcile()
    assert Admission.status(key) == :stale
  end

  test "a passing observation remains pending while current eligibility is unknown" do
    a = candidate("1")
    key = submit_ready(a)
    Admission.reconcile()
    exact = receipt(key, a)
    set(:observe, {key, a.head}, {:finished, exact})
    set(:qualify, a.head, :unknown)
    Admission.reconcile()
    assert Admission.status(key) == {:active, "attempt-1"}

    set(:qualify, a.head, :ready)
    Admission.reconcile()
    assert Admission.status(key) == {:passed, exact}
  end

  test "invalid requests and provider failures are not positive evidence" do
    assert Admission.submit(%{}) == {:error, :invalid_candidate}
    assert Admission.submit(%{candidate("1") | head: "main"}) == {:error, :invalid_candidate}
    assert Admission.status("missing") == :unknown
    a = candidate("1")
    key = submit_ready(a)
    Admission.reconcile()
    set(:observe, {key, a.head}, {:finished, %{receipt(key, a) | outcome: :failed}})
    Admission.reconcile()
    assert Admission.status(key) == :failed
  end

  test "diagnostic status does not expose journal or request contents" do
    a = candidate("1")
    assert {:ok, key} = Admission.submit(a)
    status = :sys.get_status(Admission) |> inspect(limit: :infinity)
    refute status =~ key
    refute status =~ a.repository
  end

  test "the timer reconciles a queued candidate independently of the agent lifecycle", %{opts: opts} do
    assert :ok = stop_supervised(Admission)
    start_supervised!({Admission, Keyword.put(opts, :interval_ms, 10)})
    a = candidate("1")
    key = submit_ready(a)
    assert_receive {:dispatch, {^key, _}}, 1000
    assert_receive {:observe, {^key, _}}, 1000
  end

  defp candidate(n) do
    %{repository: "example/repo", target: "main", head: String.duplicate(n, 40), base: String.duplicate("a", 40)}
  end

  defp receipt(key, a) do
    %{key: key, candidate: a, attempt: "attempt-1", outcome: :passed, evidence: "verified-receipt"}
  end

  defp submit_ready(a) do
    {:ok, key} = Admission.submit(a)
    set(:qualify, a.head, :ready)
    set(:dispatch, {key, a.head}, {:accepted, "attempt-1"})
    key
  end

  defp set(mode, key, value), do: Agent.update(FixtureProvider, &Map.put(&1, {mode, key}, value))
end
