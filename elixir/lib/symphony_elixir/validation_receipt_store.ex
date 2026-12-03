defmodule SymphonyElixir.ValidationReceiptStore do
  @moduledoc """
  Local immutable receipts for deterministic validation.

  Only the trusted coordinator may open the store and call its functions.
  Provision a private local directory with mode 0700; workers must not have
  write access to its files or any ancestor (including via a shared UID).
  Artifacts remain outside this store. Pass digests measured by a trusted
  caller from exact artifact bytes. The configured verifier authenticates every
  read and write; a cache hit cannot establish trust by itself.

  The proof is an opaque binary for the verifier, encoded as base64 on disk.
  One synchronized file is installed with an atomic no-overwrite hard link.
  A host power loss may lose a directory entry; treat a miss as a cache miss,
  not as evidence that validation already happened. Never overwrite a conflict.
  """

  alias SymphonyElixir.ValidationReuse

  @opaque t :: %__MODULE__{root: String.t(), verifier: ValidationReuse.verifier()}

  @enforce_keys [:root, :verifier]
  defstruct [:root, :verifier]

  @doc "Open a preprovisioned private directory with a trusted verifier."
  @spec open(term(), term()) :: {:ok, t()} | {:error, :invalid_store}
  def open(root, verifier) when is_binary(root) and is_function(verifier, 1) do
    root = Path.expand(root)

    if private_directory?(root) do
      {:ok, %__MODULE__{root: root, verifier: verifier}}
    else
      {:error, :invalid_store}
    end
  end

  def open(_, _), do: {:error, :invalid_store}

  @doc "Load and verify a receipt or report a miss; never accepts unverified data."
  @spec fetch(t(), term(), term()) :: {:ok, ValidationReuse.receipt()} | :miss | {:error, term()}
  def fetch(%__MODULE__{} = store, input, observed) do
    with {:ok, path} <- path(store, input),
         {:ok, receipt} <- read(path) do
      if ValidationReuse.reusable?(input, receipt, observed, store.verifier) do
        {:ok, receipt}
      else
        {:error, :receipt_mismatch}
      end
    end
  end

  @doc "Install an exact successful receipt once, or reconcile an identical existing receipt."
  @spec put(t(), term(), term(), term()) :: {:ok, :stored | :existing} | :miss | {:error, term()}
  def put(%__MODULE__{} = store, input, observed, receipt) do
    with {:ok, path} <- path(store, input),
         {:ok, bytes} <- encode(input, observed, receipt, store.verifier) do
      case install(path, bytes) do
        :ok -> {:ok, :stored}
        {:error, :eexist} -> reconcile(path, receipt)
        {:error, reason} -> {:error, {:write, reason}}
      end
    end
  end

  defp path(store, input) do
    case ValidationReuse.key(input) do
      {:ok, key} ->
        if private_directory?(store.root) do
          {:ok, Path.join(store.root, key <> ".json")}
        else
          {:error, :invalid_store}
        end

      :uncacheable ->
        :miss
    end
  end

  defp private_directory?(root) do
    case File.lstat(root) do
      {:ok, %File.Stat{type: :directory, mode: mode}} -> Bitwise.band(mode, 0o777) == 0o700
      _ -> false
    end
  end

  defp read(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, [1, key, artifacts, encoded]} when is_binary(encoded) <- Jason.decode(bytes),
         {:ok, proof} <- Base.decode64(encoded) do
      {:ok, %{key: key, outcome: :passed, artifacts: artifacts, proof: proof}}
    else
      {:error, :enoent} -> :miss
      _ -> {:error, :invalid_receipt}
    end
  end

  defp encode(input, observed, %{key: key, artifacts: artifacts, proof: proof} = receipt, verifier)
       when is_binary(proof) and map_size(receipt) == 4 do
    if ValidationReuse.reusable?(input, receipt, observed, verifier) do
      Jason.encode([1, key, artifacts, Base.encode64(proof)])
    else
      {:error, :receipt_mismatch}
    end
  end

  defp encode(_, _, _, _), do: {:error, :invalid_receipt}

  defp install(path, bytes) do
    temp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false) <> ".tmp"

    with {:ok, io} <- File.open(temp, [:write, :binary, :exclusive]) do
      try do
        with :ok <- write_and_close(io, bytes), do: File.ln(temp, path)
      after
        File.rm(temp)
      end
    end
  end

  defp write_and_close(io, bytes) do
    result = with :ok <- :file.write(io, bytes), do: :file.sync(io)
    close_result = File.close(io)
    with :ok <- result, do: close_result
  end

  defp reconcile(path, receipt) do
    case read(path) do
      {:ok, ^receipt} -> {:ok, :existing}
      {:ok, _other} -> {:error, :receipt_conflict}
      error -> error
    end
  end
end
