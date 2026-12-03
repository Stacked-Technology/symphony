defmodule SymphonyElixir.ValidationLeasesTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{ValidationLeases, ValidationReuse}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    path = Path.join(tmp, "leases.dets")

    verify = fn
      %{proof: "verified"} -> :ok
      _ -> {:error, :untrusted}
    end

    input = %{
      mode: :deterministic,
      inputs: %{"source" => ValidationReuse.digest("snapshot one")},
      toolchain: ValidationReuse.digest("toolchain"),
      environment: ValidationReuse.digest("env"),
      architecture: "arm64",
      policy: ValidationReuse.digest("validate delivery suite")
    }

    {:ok, key} = ValidationReuse.key(input)
    observed = %{"output" => ValidationReuse.digest("artifact bytes")}
    receipt = %{key: key, artifacts: observed, outcome: :passed, proof: "verified"}
    server = open_ledger(path, verify)
    %{path: path, verify: verify, input: input, key: key, observed: observed, receipt: receipt, server: server}
  end

  test "deduplicates concurrent requests and grants one bound owner one dispatch", %{server: server, input: input} do
    results =
      1..8
      |> Task.async_stream(&ValidationLeases.reserve(server, input, to_string(&1)))
      |> Enum.map(fn {:ok, {:ok, lease}} -> lease end)
      |> Enum.frequencies()

    assert [{{:reserved, owner}, 1}] = Enum.filter(results, fn {{tag, _}, _} -> tag == :reserved end)
    assert %{{:reserved, owner} => 1, {:queued, owner} => 7} == results
    assert {:error, :invalid_transition} = ValidationLeases.start(server, input, "not the owner")

    starts =
      1..8
      |> Task.async_stream(fn _ -> ValidationLeases.start(server, input, owner) end)
      |> Enum.frequencies()

    assert %{{:ok, {:ok, :dispatch}} => 1, {:ok, {:error, :invalid_transition}} => 7} == starts
    assert {:ok, {:running, ^owner}} = ValidationLeases.reserve(server, input, "other")
    assert {:ok, {:reserved, "other"}} = ValidationLeases.reserve(server, %{input | architecture: "amd64"}, "other")
  end

  test "completed receipt lookup never advances a lease and requires its observed artifact bytes", ctx do
    %{server: server, input: input, observed: observed, receipt: receipt} = ctx
    assert :miss = ValidationLeases.completed_receipt(server, input, "reader", observed)
    assert {:ok, {:reserved, "producer"}} = ValidationLeases.reserve(server, input, "producer")
    assert :miss = ValidationLeases.completed_receipt(server, input, "reader", observed)
    assert {:ok, :dispatch} = ValidationLeases.start(server, input, "producer")
    assert :miss = ValidationLeases.completed_receipt(server, input, "reader", observed)
    assert {:ok, :completed} = ValidationLeases.complete(server, input, "producer", receipt, observed)
    assert :miss = ValidationLeases.completed_receipt(server, input, "reader", %{})
    assert {:ok, ^receipt} = ValidationLeases.completed_receipt(server, input, "reader", observed)
  end

  test "only retires a queued snapshot for a separately queued, distinct replacement", %{server: server, input: input} do
    newer = %{input | inputs: %{"source" => ValidationReuse.digest("snapshot two")}}
    {:ok, next} = ValidationReuse.key(newer)

    assert {:ok, {:reserved, "first"}} = ValidationLeases.reserve(server, input, "first")
    assert {:error, :invalid_replacement} = ValidationLeases.supersede(server, input, "first", newer)
    assert {:error, :invalid_replacement} = ValidationLeases.supersede(server, input, "first", input)
    assert {:ok, {:reserved, "next"}} = ValidationLeases.reserve(server, newer, "next")
    assert {:error, :invalid_transition} = ValidationLeases.supersede(server, input, "next", newer)
    assert {:ok, :superseded} = ValidationLeases.supersede(server, input, "first", newer)
    assert {:ok, {:superseded, ^next}} = ValidationLeases.reserve(server, input, "someone")
    assert {:error, :invalid_transition} = ValidationLeases.start(server, input, "first")
    assert {:ok, :dispatch} = ValidationLeases.start(server, newer, "next")
    assert {:error, :invalid_transition} = ValidationLeases.supersede(server, newer, "next", input)
  end

  test "classifies previous execution after restart and only accepts trusted exact evidence", ctx do
    %{server: server, path: path, verify: verify, input: input, observed: observed, receipt: receipt} = ctx
    assert {:ok, {:reserved, "first"}} = ValidationLeases.reserve(server, input, "first")
    assert {:ok, :dispatch} = ValidationLeases.start(server, input, "first")
    assert :ok = stop_supervised(:owner)
    reopened = open_ledger(path, verify)
    assert {:ok, {:reconcile, "first"}} = ValidationLeases.reserve(reopened, input, "second")
    assert {:error, :invalid_transition} = ValidationLeases.start(reopened, input, "first")
    assert {:error, :invalid_transition} = ValidationLeases.complete(reopened, input, "second", receipt, observed)
    assert {:error, :invalid_receipt} = ValidationLeases.complete(reopened, input, "first", receipt, %{})

    forged = %{receipt | proof: "other evidence"}
    assert {:error, :invalid_receipt} = ValidationLeases.complete(reopened, input, "first", forged, observed)
    malformed = %{receipt | proof: :atom}
    assert {:error, :invalid_receipt} = ValidationLeases.complete(reopened, input, "first", malformed, observed)
    assert {:ok, :completed} = ValidationLeases.complete(reopened, input, "first", receipt, observed)
    assert {:ok, :completed} = ValidationLeases.complete(reopened, input, "first", receipt, observed)
    assert {:ok, {:reconcile, "first"}} = ValidationLeases.reserve(reopened, input, "second")
    assert {:ok, {:receipt, ^receipt}} = ValidationLeases.reserve(reopened, input, "second", observed)

    assert :ok = stop_supervised(:owner)
    revoked = open_ledger(path, fn _ -> {:error, :revoked} end)
    assert {:ok, {:reconcile, "first"}} = ValidationLeases.reserve(revoked, input, "second", observed)
  end

  test "explicitly uncertain attempts cannot be redispatched", ctx do
    %{server: server, input: input, receipt: receipt, observed: observed} = ctx
    assert {:ok, {:reserved, "first"}} = ValidationLeases.reserve(server, input, "first")
    assert {:error, :invalid_transition} = ValidationLeases.uncertain(server, input, "first")
    assert {:ok, :dispatch} = ValidationLeases.start(server, input, "first")
    assert {:error, :invalid_transition} = ValidationLeases.uncertain(server, input, "second")
    assert {:ok, :reconcile} = ValidationLeases.uncertain(server, input, "first")
    assert {:ok, :reconcile} = ValidationLeases.uncertain(server, input, "first")
    assert {:ok, {:reconcile, "first"}} = ValidationLeases.reserve(server, input, "second")
    assert {:error, :invalid_transition} = ValidationLeases.start(server, input, "first")
    assert {:ok, :completed} = ValidationLeases.complete(server, input, "first", receipt, observed)
  end

  test "rejects nondeterministic identities and malformed owners", %{server: server, input: input} do
    for mode <- [:live, :security, :uncached] do
      excluded = %{input | mode: mode}
      assert :uncacheable = ValidationLeases.reserve(server, excluded, "owner")
      assert :uncacheable = ValidationLeases.start(server, excluded, "owner")
    end

    assert {:error, :invalid_owner} = ValidationLeases.reserve(server, input, "")
    assert {:error, :invalid_owner} = ValidationLeases.reserve(server, input, self())
  end

  test "fails closed on unexpected ledger entries", ctx do
    assert :ok = stop_supervised(:owner)
    {:ok, table} = :dets.open_file(:validation_test_writer, file: String.to_charlist(ctx.path))
    bad_revision = %{ctx.input | architecture: "amd64"}
    {:ok, bad_key} = ValidationReuse.key(bad_revision)
    :ok = :dets.insert(table, [{ctx.key, {1, {:running, "owner", "bad-boot"}}}, {bad_key, {2, {:queued, "other"}}}])
    :ok = :dets.close(table)
    reopened = open_ledger(ctx.path, ctx.verify)

    assert {:error, :validation_ledger_unavailable} = ValidationLeases.reserve(reopened, ctx.input, "other")
    assert {:error, :validation_ledger_unavailable} = ValidationLeases.start(reopened, bad_revision, "other")
  end

  test "does not start on unsafe setup" do
    assert :ok = stop_supervised(:owner)

    assert {:error, {:validation_ledger_unavailable, _}} =
             start_supervised({ValidationLeases, {"relative", fn _ -> :ok end}}, id: :owner)
  end

  defp open_ledger(path, verify) do
    start_supervised!({ValidationLeases, {path, verify}}, id: :owner)
  end
end
