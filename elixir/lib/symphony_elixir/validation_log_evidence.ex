defmodule SymphonyElixir.ValidationLogEvidence do
  @moduledoc """
  Keep command output within the trusted validation boundary.

  An optional operator capture receives a generated opaque key, exact worker
  evidence and bounded output. It may register a private, access-controlled
  diagnostic or a redacted excerpt. Acknowledge after durable registration.
  The capture must never send raw output to a worker or public destination.
  Neither the output nor a capture error is included in delivery evidence.
  """

  @type capture :: (String.t(), map(), binary() -> :ok | :error)

  @doc false
  @spec capture(capture() | nil, map(), [binary()] | nil) :: map()
  def capture(capture, evidence, chunks) when is_function(capture, 3) and is_list(chunks) do
    key = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)

    case capture.(key, evidence, IO.iodata_to_binary(Enum.reverse(chunks))) do
      :ok -> Map.put(evidence, :log_ref, key)
      _ -> evidence
    end
  catch
    _, _ -> evidence
  end

  def capture(_, evidence, _), do: evidence

  @doc false
  @spec reference?(term()) :: boolean()
  def reference?(value) when is_binary(value) and byte_size(value) in 1..160 do
    Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, value)
  end

  def reference?(_), do: false
end
