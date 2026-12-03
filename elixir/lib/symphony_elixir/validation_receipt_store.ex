defmodule SymphonyElixir.ValidationReceiptStore do
  @moduledoc """
  Local immutable receipts for deterministic validation.

  Only the trusted coordinator may open the store and call its functions.
  Provision a private local directory with mode 0700; workers must not have
  write access to its files or any ancestor (including via a shared UID).
  The configured verifier authenticates every receipt read and write. To use
  the optional artifact cache, install exact bytes from an isolated producer
  and put its signed receipt once they are available by content digest.
  Artifact content alone establishes no producer identity.

  The proof is an opaque binary for the verifier, encoded as base64 on disk.
  One synchronized file is installed with an atomic no-overwrite hard link.
  A host power loss may lose a directory entry; treat a miss as a cache miss,
  not as evidence that validation already happened. Never overwrite a conflict.
  """

  alias SymphonyElixir.ValidationReuse

  @max_artifact_bytes 64 * 1024 * 1024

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

  @doc "Install one exact build output by digest. The staging directory must have no concurrent writers."
  @spec put_artifact(t(), Path.t()) :: {:ok, ValidationReuse.digest()} | {:error, atom()}
  def put_artifact(%__MODULE__{} = store, source) do
    with {:ok, bytes} <- artifact_bytes(source, 1),
         digest = ValidationReuse.digest(bytes),
         {:ok, path} <- artifact_path(store, digest) do
      install_artifact(store, path, digest, bytes)
    end
  end

  defp install_artifact(store, path, digest, bytes) do
    case install(path, bytes) do
      :ok -> {:ok, digest}
      {:error, :eexist} -> with {:ok, _} <- read_artifact(store, digest), do: {:ok, digest}
      _ -> {:error, :artifact_unavailable}
    end
  end

  @doc "Return exact bytes for an already authorized digest, after measuring them again."
  @spec read_artifact(t(), ValidationReuse.digest()) :: {:ok, binary()} | {:error, atom()}
  def read_artifact(%__MODULE__{} = store, digest) do
    with {:ok, path} <- artifact_path(store, digest),
         {:ok, bytes} <- artifact_bytes(path, :any),
         ^digest <- ValidationReuse.digest(bytes) do
      {:ok, bytes}
    else
      _ -> {:error, :artifact_unavailable}
    end
  end

  @doc "Reverify the exact producer receipt and every declared artifact's actual bytes."
  @spec fetch_artifacts(t(), term(), [String.t()]) :: {:ok, ValidationReuse.receipt()} | :miss | {:error, term()}
  def fetch_artifacts(%__MODULE__{} = store, input, [_ | _] = names) do
    with {:ok, path} <- path(store, input),
         {:ok, %{artifacts: artifacts} = receipt} when is_map(artifacts) <- read(path),
         true <- Enum.sort(names) == Enum.sort(Map.keys(artifacts)),
         true <- ValidationReuse.reusable?(input, receipt, artifacts, store.verifier),
         true <- Enum.all?(artifacts, fn {_name, digest} -> match?({:ok, _}, read_artifact(store, digest)) end) do
      {:ok, receipt}
    else
      :miss -> :miss
      _ -> {:error, :artifact_receipt_unverified}
    end
  end

  defp artifact_path(store, digest) do
    if is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) and private_directory?(store.root) do
      {:ok, Path.join(store.root, digest <> ".blob")}
    else
      {:error, :invalid_artifact}
    end
  end

  defp artifact_bytes(path, links) do
    with {:ok, %File.Stat{type: :regular, links: count, size: size} = expected} <- File.lstat(path, time: :posix),
         true <- size <= @max_artifact_bytes and (links == :any or links == count),
         {:ok, {:ok, bytes}} <- File.open(path, [:read, :binary, :raw], &read_artifact_bytes(&1, expected, links)) do
      {:ok, bytes}
    else
      _ -> {:error, :invalid_artifact}
    end
  end

  defp read_artifact_bytes(io, expected, links) do
    stable = [:type, :size, :inode, :major_device, :minor_device, :mtime]
    # Installing a blob can remove its temporary hard link while readers verify it.
    fields = if links == :any, do: stable, else: [:links, :ctime | stable]
    identity = Map.take(expected, fields)

    with {:ok, stat} <- :file.read_file_info(io, time: :posix),
         ^identity <- Map.take(File.Stat.from_record(stat), fields),
         {:ok, bytes} <- read_exact(io, expected.size),
         {:ok, final} <- :file.read_file_info(io, time: :posix),
         ^identity <- Map.take(File.Stat.from_record(final), fields) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  defp read_exact(io, size) do
    case :file.pread(io, 0, size + 1) do
      {:ok, bytes} when byte_size(bytes) == size -> {:ok, bytes}
      :eof when size == 0 -> {:ok, <<>>}
      _ -> :error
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

  @doc false
  @spec private_directory?(term()) :: boolean()
  def private_directory?(root) when is_binary(root) do
    case File.lstat(root) do
      {:ok, %File.Stat{type: :directory, mode: mode}} -> Bitwise.band(mode, 0o777) == 0o700
      _ -> false
    end
  end

  def private_directory?(_), do: false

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
