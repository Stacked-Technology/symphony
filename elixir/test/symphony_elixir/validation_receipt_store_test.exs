defmodule SymphonyElixir.ValidationReceiptStoreTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{ValidationReceiptStore, ValidationReuse}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "receipts")
    File.mkdir!(root)
    File.chmod!(root, 0o700)

    input = %{
      mode: :deterministic,
      inputs: %{"lock" => ValidationReuse.digest("dependencies")},
      toolchain: ValidationReuse.digest("toolchain"),
      environment: ValidationReuse.digest("environment"),
      architecture: "arm64",
      policy: ValidationReuse.digest("trusted coordinator")
    }

    observed = %{"bundle" => ValidationReuse.digest("build bytes")}
    {:ok, key} = ValidationReuse.key(input)
    receipt = %{key: key, outcome: :passed, artifacts: observed, proof: <<0, 255>>}

    verify = fn
      %{proof: proof} when proof in [<<0, 255>>, <<1>>] -> :ok
      _ -> {:error, :untrusted}
    end

    {:ok, store} = ValidationReceiptStore.open(root, verify)
    %{root: root, path: Path.join(root, key <> ".json"), input: input, observed: observed, receipt: receipt, store: store, verify: verify}
  end

  test "one exact immutable record survives reopening; other writers reconcile", ctx do
    %{root: root, store: store, input: input, observed: observed, receipt: receipt, verify: verify} = ctx
    assert :miss = ValidationReceiptStore.fetch(store, input, observed)

    results =
      1..8
      |> Task.async_stream(fn _ -> ValidationReceiptStore.put(store, input, observed, receipt) end)
      |> Enum.frequencies()

    assert %{{:ok, {:ok, :existing}} => 7, {:ok, {:ok, :stored}} => 1} == results
    assert {:ok, reopened} = ValidationReceiptStore.open(root, verify)
    assert {:ok, ^receipt} = ValidationReceiptStore.fetch(reopened, input, observed)
    assert {:error, :receipt_conflict} = ValidationReceiptStore.put(reopened, input, observed, %{receipt | proof: <<1>>})
    assert {:ok, ^receipt} = ValidationReceiptStore.fetch(reopened, input, observed)
    assert [Path.basename(ctx.path)] == File.ls!(root)
  end

  test "does not reuse an uncacheable input, unauthenticated receipt or wrong artifacts", ctx do
    %{root: root, store: store, input: input, observed: observed, receipt: receipt} = ctx
    nondeterministic = %{input | mode: :live}
    assert :miss = ValidationReceiptStore.put(store, nondeterministic, observed, receipt)
    assert :miss = ValidationReceiptStore.fetch(store, nondeterministic, observed)
    assert {:error, :receipt_mismatch} = ValidationReceiptStore.put(store, input, observed, %{receipt | proof: <<3>>})
    assert {:error, :invalid_receipt} = ValidationReceiptStore.put(store, input, observed, %{receipt | proof: :not_a_binary})
    assert {:error, :receipt_mismatch} = ValidationReceiptStore.put(store, input, %{}, receipt)
    assert [] = File.ls!(root)
    assert {:ok, :stored} = ValidationReceiptStore.put(store, input, observed, receipt)
    assert {:error, :receipt_mismatch} = ValidationReceiptStore.fetch(store, input, %{})
    changed = %{input | architecture: "amd64"}
    assert :miss = ValidationReceiptStore.fetch(store, changed, observed)
    assert {:ok, revoked} = ValidationReceiptStore.open(root, fn _ -> {:error, :revoked} end)
    assert {:error, :receipt_mismatch} = ValidationReceiptStore.fetch(revoked, input, observed)
  end

  test "fails closed on corrupt encoding or a valid encoding with mismatched identity", ctx do
    %{store: store, input: input, observed: observed, receipt: receipt, path: path} = ctx

    for bytes <- ["{", "[1,\"key\",{},\"!\" ]", "[1,\"key\",{},123]", :erlang.term_to_binary(:passed)] do
      File.write!(path, bytes)
      assert {:error, :invalid_receipt} = ValidationReceiptStore.fetch(store, input, observed)
      assert {:error, :invalid_receipt} = ValidationReceiptStore.put(store, input, observed, receipt)
      assert File.read!(path) == bytes
    end

    File.write!(path, Jason.encode!([1, "another key", observed, Base.encode64(receipt.proof)]))
    assert {:error, :receipt_mismatch} = ValidationReceiptStore.fetch(store, input, observed)
  end

  test "does not follow a symlink at the receipt or root and rechecks directory permissions", ctx do
    %{root: root, store: store, input: input, observed: observed, receipt: receipt, path: path, verify: verify} = ctx
    tmp = ctx.tmp_dir
    other = Path.join(tmp, "outside")
    File.write!(other, "outside")
    File.ln_s!(other, path)
    assert {:error, :invalid_receipt} = ValidationReceiptStore.fetch(store, input, observed)
    assert {:error, :invalid_receipt} = ValidationReceiptStore.put(store, input, observed, receipt)
    assert File.read!(other) == "outside"

    alias_root = Path.join(tmp, "alias")
    File.ln_s!(root, alias_root)
    assert {:error, :invalid_store} = ValidationReceiptStore.open(alias_root, verify)
    assert {:error, :invalid_store} = ValidationReceiptStore.open(root, nil)
    File.chmod!(root, 0o770)
    assert {:error, :invalid_store} = ValidationReceiptStore.fetch(store, input, observed)
    assert {:error, :invalid_store} = ValidationReceiptStore.put(store, input, observed, receipt)
  end

  test "persistent write errors do not report a cache hit", ctx do
    {limit, 0} = System.cmd("getconf", ["PATH_MAX", ctx.tmp_dir])
    max_length = limit |> String.trim() |> String.to_integer()
    # There is room for the final receipt name but not its atomic staging name.
    root = reach_length(ctx.tmp_dir, max_length - 80)
    File.chmod!(root, 0o700)
    assert {:ok, store} = ValidationReceiptStore.open(root, ctx.verify)
    assert {:error, {:write, :enametoolong}} = ValidationReceiptStore.put(store, ctx.input, ctx.observed, ctx.receipt)
    assert :miss = ValidationReceiptStore.fetch(store, ctx.input, ctx.observed)

    source = Path.join(ctx.tmp_dir, "artifact")
    File.write!(source, "build bytes")
    assert {:error, :artifact_unavailable} = ValidationReceiptStore.put_artifact(store, source)
    assert {:error, :artifact_unavailable} = ValidationReceiptStore.read_artifact(store, ctx.observed["bundle"])
  end

  test "authenticates the receipt and measures the exact immutable build artifact before reuse", ctx do
    source = Path.join(ctx.tmp_dir, "bundle")
    File.write!(source, "build bytes")
    digest = ctx.observed["bundle"]
    blob = Path.join(ctx.root, digest <> ".blob")

    assert {:ok, ^digest} = ValidationReceiptStore.put_artifact(ctx.store, source)
    assert {:ok, ^digest} = ValidationReceiptStore.put_artifact(ctx.store, source)
    assert {:ok, "build bytes"} = ValidationReceiptStore.read_artifact(ctx.store, digest)
    assert :miss = ValidationReceiptStore.fetch_artifacts(ctx.store, ctx.input, ["bundle"])
    assert {:ok, :stored} = ValidationReceiptStore.put(ctx.store, ctx.input, ctx.observed, ctx.receipt)

    assert {:ok, receipt} = ValidationReceiptStore.fetch_artifacts(ctx.store, ctx.input, ["bundle"])
    assert receipt == ctx.receipt
    assert {:error, :artifact_receipt_unverified} = ValidationReceiptStore.fetch_artifacts(ctx.store, ctx.input, ["other"])

    assert {:ok, revoked} = ValidationReceiptStore.open(ctx.root, fn _ -> {:error, :revoked} end)
    assert {:error, :artifact_receipt_unverified} = ValidationReceiptStore.fetch_artifacts(revoked, ctx.input, ["bundle"])

    File.write!(blob, "corruption!")
    assert {:error, :artifact_unavailable} = ValidationReceiptStore.read_artifact(ctx.store, digest)
    assert {:error, :artifact_unavailable} = ValidationReceiptStore.put_artifact(ctx.store, source)
    assert {:error, :artifact_receipt_unverified} = ValidationReceiptStore.fetch_artifacts(ctx.store, ctx.input, ["bundle"])
    assert File.read!(blob) == "corruption!"

    File.rm!(blob)
    assert {:error, :artifact_receipt_unverified} = ValidationReceiptStore.fetch_artifacts(ctx.store, ctx.input, ["bundle"])
  end

  test "concurrent producers reconcile identical build bytes by digest", ctx do
    source = Path.join(ctx.tmp_dir, "common-output")
    File.write!(source, "same bytes")
    digest = ValidationReuse.digest("same bytes")

    results =
      1..16
      |> Task.async_stream(fn _ -> ValidationReceiptStore.put_artifact(ctx.store, source) end, max_concurrency: 16)
      |> Enum.frequencies()

    assert results == %{{:ok, {:ok, digest}} => 16}
    assert [digest <> ".blob"] == File.ls!(ctx.root)
  end

  test "an artifact source must be a regular, unaliased file", ctx do
    source = Path.join(ctx.tmp_dir, "source")
    hardlink = Path.join(ctx.tmp_dir, "hardlink")
    symlink = Path.join(ctx.tmp_dir, "symlink")
    File.write!(source, <<>>)
    File.ln!(source, hardlink)
    File.ln_s!(source, symlink)

    for path <- [ctx.tmp_dir, hardlink, symlink], do: assert({:error, :invalid_artifact} = ValidationReceiptStore.put_artifact(ctx.store, path))
    assert [] = File.ls!(ctx.root)
    File.rm!(hardlink)
    assert {:ok, digest} = ValidationReceiptStore.put_artifact(ctx.store, source)
    assert {:ok, <<>>} = ValidationReceiptStore.read_artifact(ctx.store, digest)
  end

  test "rejects artifact bytes that disagree with the measured file size", ctx do
    proc_status = "/proc/self/status"

    case File.lstat(proc_status) do
      {:ok, %File.Stat{type: :regular, size: 0}} ->
        # Procfs reports zero size even though its kernel-generated status has bytes.
        assert {:error, :invalid_artifact} = ValidationReceiptStore.put_artifact(ctx.store, proc_status)

      _ ->
        check_concurrent_truncation(ctx)
    end

    assert File.ls!(ctx.root) == []
  end

  defp check_concurrent_truncation(ctx) do
    session = :trace.session_create(:changing_artifact, self(), [])
    previous_priority = Process.flag(:priority, :high)
    returns = [{:_, [], [{:return_trace}]}]

    try do
      assert :trace.function(session, {:file, :read_file_info, 2}, returns, [:local]) == 1
      assert :trace.function(session, {:file, :pread, 3}, returns, [:local]) == 1

      # Stop once the read encounters the shortened file. Finishing the read before
      # the truncation or catching the change at the final fstat is also valid.
      Enum.find(1..128, fn _ -> truncate_open_artifact(ctx, session) end)
    after
      :trace.session_destroy(session)
      Process.flag(:priority, previous_priority)
    end
  end

  defp truncate_open_artifact(ctx, session) do
    source = Path.join(ctx.tmp_dir, "changing-bundle")
    size = 4 * 1024 * 1024
    {:ok, writer} = :file.open(source, [:raw, :binary, :read, :write])

    try do
      {:ok, ^size} = :file.position(writer, size)
      :ok = :file.truncate(writer)
      {:ok, 0} = :file.position(writer, 0)

      reader =
        Task.async(fn ->
          Process.flag(:priority, :low)

          receive do
            :read -> ValidationReceiptStore.put_artifact(ctx.store, source)
          end
        end)

      pid = reader.pid
      1 = :trace.process(session, pid, true, [:call])
      send(pid, :read)
      assert_receive {:trace, ^pid, :return_from, {:file, :read_file_info, 2}, {:ok, measured}}, 2_000
      assert elem(measured, 1) == size
      assert :file.truncate(writer) == :ok

      assert_receive {:trace, ^pid, :return_from, {:file, :pread, 3}, read}, 2_000
      result = Task.await(reader)

      if match?({:ok, bytes} when byte_size(bytes) == size, read) do
        case result do
          {:ok, digest} -> File.rm!(Path.join(ctx.root, digest <> ".blob"))
          {:error, :invalid_artifact} -> :ok
        end

        false
      else
        assert result == {:error, :invalid_artifact}
        true
      end
    after
      :file.close(writer)
      File.rm!(source)
    end
  end

  defp reach_length(root, length) do
    case length - byte_size(root) do
      0 ->
        root

      remaining ->
        segment = min(100, remaining - 1)
        segment = if remaining - segment == 2, do: segment - 1, else: segment
        next = Path.join(root, String.duplicate("x", segment))
        File.mkdir!(next)
        reach_length(next, length)
    end
  end
end
