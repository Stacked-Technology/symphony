defmodule SymphonyElixir.ValidationReuseTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ValidationReuse

  @a String.duplicate("a", 64)
  @b String.duplicate("b", 64)
  @specification %{
    mode: :deterministic,
    inputs: %{"source" => @a, "indirect dependency" => @b},
    toolchain: @a,
    environment: @b,
    architecture: "linux/arm64",
    policy: @a
  }

  test "all input domains matter and map insertion order does not" do
    assert {:ok, key} = ValidationReuse.key(@specification)
    assert key =~ ~r/\A[0-9a-f]{64}\z/
    reordered = Map.new([{"indirect dependency", @b}, {"source", @a}])
    assert {:ok, ^key} = ValidationReuse.key(%{@specification | inputs: reordered})

    for {field, changed} <- [
          inputs: %{"source" => @a, "indirect dependency" => @a},
          toolchain: @b,
          environment: @a,
          architecture: "linux/amd64",
          policy: @b
        ] do
      assert {:ok, other} = ValidationReuse.key(Map.put(@specification, field, changed))
      refute other == key
    end
  end

  test "defaults to no sharing for unsupported policies, missing data and malformed digests" do
    for spec <- [
          %{@specification | mode: :live},
          %{@specification | inputs: %{}},
          %{@specification | inputs: %{"" => @a}},
          %{@specification | inputs: %{"file" => String.upcase(@a)}},
          %{@specification | inputs: %{"file" => nil}},
          %{@specification | environment: "unknown"},
          %{@specification | architecture: ""},
          Map.delete(@specification, :policy),
          Map.put(@specification, :extra, true)
        ] do
      assert :uncacheable = ValidationReuse.key(spec)
    end
  end

  test "verifier must attest exact receipt and observed artifact bytes must match" do
    {:ok, key} = ValidationReuse.key(@specification)
    good_artifacts = %{"output" => ValidationReuse.digest("validated artifact")}
    receipt = %{key: key, outcome: :passed, artifacts: good_artifacts, proof: :test_proof}

    verify = fn
      ^receipt -> :ok
      _ -> {:error, :untrusted}
    end

    assert ValidationReuse.reusable?(@specification, receipt, good_artifacts, verify)
    refute ValidationReuse.reusable?(@specification, %{receipt | proof: :untrusted}, good_artifacts, verify)
    refute ValidationReuse.reusable?(@specification, receipt, good_artifacts, nil)

    refute ValidationReuse.reusable?(@specification, receipt, good_artifacts, fn _ ->
             raise "verification service failed"
           end)

    assert ValidationReuse.reusable?(@specification, %{receipt | artifacts: %{}}, %{}, fn _ -> :ok end)

    for {candidate, artifacts} <- [
          {receipt, %{"output" => ValidationReuse.digest("tampered artifact")}},
          {receipt, %{}},
          {%{receipt | key: @b}, good_artifacts},
          {%{receipt | outcome: :failed}, good_artifacts},
          {%{receipt | artifacts: nil}, nil}
        ] do
      refute ValidationReuse.reusable?(@specification, candidate, artifacts, fn _ -> flunk("unbound receipt") end)
    end
  end

  test "speculative receipt identities stay separate from publication identities" do
    speculative = Map.put(@specification, :purpose, :speculative)
    assert {:ok, ordinary} = ValidationReuse.key(@specification)
    assert {:ok, advisory} = ValidationReuse.key(speculative)
    assert "symphony-speculative:v1:" <> namespaced = advisory
    assert namespaced =~ ~r/\A[0-9a-f]{64}\z/
    refute namespaced == ordinary
    refute ValidationReuse.speculative_key?(ordinary)
    assert ValidationReuse.speculative_key?(advisory)

    receipt = %{key: advisory, outcome: :passed, artifacts: %{}, proof: :test_proof}
    assert ValidationReuse.reusable?(speculative, receipt, %{}, fn _ -> :ok end)
    refute ValidationReuse.reusable?(@specification, receipt, %{}, fn _ -> flunk("wrong trust domain") end)
    assert :uncacheable = ValidationReuse.key(Map.put(speculative, :mode, :live))
  end

  test "known SHA-256 test vector" do
    assert ValidationReuse.digest("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  end
end
