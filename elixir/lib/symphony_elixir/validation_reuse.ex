defmodule SymphonyElixir.ValidationReuse do
  @moduledoc """
  Exact identities and verified receipts for opt-in deterministic validation.

  The trusted caller must supply complete immutable digests for all transitive
  inputs, plus digests for toolchain and effective environment and policy. Do
  not include credentials or raw environment values. Unknown or incomplete
  inputs are not cacheable. The policy digest should cover the trust domain,
  validation command, and anything else affecting what the result means.

  The verifier belongs to the trusted coordinator, not the cache or worker.
  It must authenticate the entire receipt (including its exact input and
  artifact digests) against that policy and reject revoked or expired proofs.
  This module does not store, fetch, or authenticate cache entries itself.
  """

  @speculative_prefix "symphony-speculative:v1:"

  @type digest :: String.t()
  @type key :: String.t()
  @type digests :: %{optional(String.t()) => digest()}
  @type receipt :: %{key: key(), outcome: :passed, artifacts: digests(), proof: term()}
  @type verifier :: (receipt() -> :ok | {:error, term()})

  @doc "Return an exact reusable key, with a separate namespace for speculative work."
  @spec key(term()) :: {:ok, key()} | :uncacheable
  def key(%{purpose: :speculative} = spec) do
    with {:ok, exact} <- key(Map.delete(spec, :purpose)) do
      {:ok, @speculative_prefix <> digest("speculative:" <> exact)}
    end
  end

  def key(
        %{
          mode: :deterministic,
          inputs: inputs,
          toolchain: toolchain,
          environment: environment,
          architecture: architecture,
          policy: policy
        } = spec
      )
      when map_size(spec) == 6 and is_map(inputs) and map_size(inputs) > 0 and is_binary(architecture) and
             byte_size(architecture) > 0 do
    if digest?(toolchain) and digest?(environment) and digest?(policy) and digest_map?(inputs) do
      identity = {:symphony_validation, 1, Enum.sort(inputs), toolchain, environment, architecture, policy}
      {:ok, digest(:erlang.term_to_binary(identity, minor_version: 2))}
    else
      :uncacheable
    end
  end

  def key(_), do: :uncacheable

  @doc "Identify the key namespace reserved for speculative evidence."
  @spec speculative_key?(term()) :: boolean()
  def speculative_key?(@speculative_prefix <> _), do: true
  def speculative_key?(_), do: false

  @doc """
  Accept only a successful, authentic receipt for the exact key and artifacts.

  Supply digests measured by the trusted caller from the actual artifact bytes,
  not untrusted metadata. An empty map represents a result without artifacts.
  """
  @spec reusable?(term(), term(), term(), term()) :: boolean()
  def reusable?(input, receipt, observed_artifacts, verify) when is_function(verify, 1) do
    with {:ok, key} <- key(input),
         %{key: ^key, outcome: :passed, artifacts: ^observed_artifacts, proof: _} <- receipt,
         true <- digest_map?(observed_artifacts) do
      verify.(receipt) == :ok
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def reusable?(_, _, _, _), do: false

  @doc "Compute the lowercase SHA-256 digest of exact bytes."
  @spec digest(binary()) :: digest()
  def digest(bytes) when is_binary(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp digest_map?(values) when is_map(values) do
    Enum.all?(values, fn {name, value} -> is_binary(name) and byte_size(name) > 0 and digest?(value) end)
  end

  defp digest_map?(_), do: false

  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
end
