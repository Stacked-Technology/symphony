defmodule SymphonyElixir.ValidationBuildCacheTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{ValidationBuildCache, ValidationReceiptStore}

  @moduletag :tmp_dir
  @job %{placement: %{isolation_pool: "test"}, validation_input: %{inputs: %{}}}

  setup %{tmp_dir: dir} do
    exports = private_dir(Path.join(dir, "exports"))
    checkout = private_dir(Path.join(dir, "checkout"))
    receipts = private_dir(Path.join(dir, "receipts"))
    {:ok, store} = ValidationReceiptStore.open(receipts, fn _ -> {:error, :untrusted} end)

    settings = %{
      artifact_cache: %{staging_root: exports, outputs: ["bundle"]},
      launch: %{checkout: checkout},
      receipt_store: store
    }

    %{settings: settings, exports: exports, receipts: receipts, store: store}
  end

  test "malformed cache policy is rejected before it creates storage", %{settings: settings, exports: root} do
    for policy <- [
          %{settings | artifact_cache: %{staging_root: root, outputs: []}},
          %{settings | artifact_cache: %{staging_root: :unset, outputs: ["bundle"]}},
          %{settings | artifact_cache: %{staging_root: root, outputs: [:bundle]}},
          Map.put(settings, :tool_cache, %{root: root, kind: :unknown}),
          Map.delete(settings, :receipt_store)
        ] do
      assert ValidationBuildCache.plan(policy, @job) == {:error, :invalid_cache_settings}
    end

    assert File.ls!(root) == []
  end

  test "requires every cache location's filesystem ancestry to be readable", %{settings: settings, tmp_dir: root} do
    {limit, 0} = System.cmd("getconf", ["PATH_MAX", root])
    max_bytes = String.to_integer(String.trim(limit))
    # The directory itself exists. Looking up its parent using /.. exceeds PATH_MAX.
    long_root = reach_size(root, max_bytes - 2)
    File.chmod!(long_root, 0o700)
    assert ValidationReceiptStore.private_directory?(long_root)
    assert File.stat(long_root <> "/..") == {:error, :enametoolong}

    policy = %{settings | artifact_cache: %{staging_root: long_root, outputs: ["bundle"]}}
    assert ValidationBuildCache.plan(policy, @job) == {:error, :invalid_cache_settings}
    assert File.ls!(long_root) == []
  end

  test "collecting outputs requires a private staging directory and regular artifact bytes", ctx do
    assert {:ok, cache} = ValidationBuildCache.plan(ctx.settings, @job)
    assert ValidationBuildCache.collect(cache, nil, ctx.store) == {:error, :invalid_export}
    assert {:ok, staging, _} = ValidationBuildCache.start(cache)

    private = Path.join(ctx.tmp_dir, "outside-export")
    File.write!(private, "outside the producer's export")
    File.ln_s!(private, Path.join(staging, "bundle"))

    assert ValidationBuildCache.collect(cache, staging, ctx.store) == {:error, :invalid_artifact}
    assert File.ls!(ctx.receipts) == []
  end

  defp private_dir(path) do
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    path
  end

  defp reach_size(root, length) when byte_size(root) == length, do: root

  defp reach_size(root, length) do
    remaining = length - byte_size(root)
    segment = min(100, remaining - 1)
    segment = if remaining - segment == 2, do: segment - 1, else: segment
    next = Path.join(root, String.duplicate("x", segment))
    File.mkdir!(next)
    reach_size(next, length)
  end
end
