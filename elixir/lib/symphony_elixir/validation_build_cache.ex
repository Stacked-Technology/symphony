defmodule SymphonyElixir.ValidationBuildCache do
  @moduledoc false

  alias SymphonyElixir.{ValidationReceiptStore, ValidationReuse}

  @type artifacts :: %{staging_root: Path.t(), outputs: [String.t()]}
  @type tools :: %{root: Path.t(), kind: :ccache | :go}
  @type plan :: %{artifacts: artifacts() | nil, tools: tools() | nil, namespace: String.t()}

  @spec plan(map(), map()) :: {:ok, plan()} | {:error, :invalid_cache_settings}
  def plan(settings, job) do
    artifacts = Map.get(settings, :artifact_cache)
    tools = Map.get(settings, :tool_cache)

    with true <- artifact_settings?(artifacts) and tool_settings?(tools),
         true <- separate_roots?(settings, artifacts, tools) do
      inputs = Map.delete(job.validation_input.inputs, "symphony.exact-delivery")
      specification = job.validation_input |> Map.delete(:purpose) |> Map.put(:inputs, inputs)
      namespace = {specification, job.placement.isolation_pool, Map.get(job, :cache_scope)}
      {:ok, %{artifacts: artifacts, tools: tools, namespace: digest(namespace)}}
    else
      _ -> {:error, :invalid_cache_settings}
    end
  end

  @spec bind(plan(), map()) :: map()
  def bind(%{artifacts: nil, tools: nil}, inputs), do: Map.delete(inputs, "symphony.exact-build-cache")

  def bind(plan, inputs) do
    outputs = if plan.artifacts, do: Enum.sort(plan.artifacts.outputs), else: []
    tool_kind = if plan.tools, do: plan.tools.kind
    Map.put(inputs, "symphony.exact-build-cache", digest({1, outputs, tool_kind}))
  end

  @spec fetch(plan(), ValidationReceiptStore.t(), map(), boolean()) ::
          {:ok, ValidationReuse.receipt()} | :miss | {:error, term()}
  def fetch(%{artifacts: %{outputs: outputs}}, store, input, false),
    do: ValidationReceiptStore.fetch_artifacts(store, input, outputs)

  def fetch(_, _, _, _), do: :miss

  @spec start(plan()) :: {:ok, Path.t() | nil, [{String.t(), Path.t()}]} | {:error, atom()}
  def start(plan) do
    with {:ok, namespace} <- tool_directory(plan.tools, plan.namespace),
         {:ok, staging} <- temporary_directory(plan, namespace) do
      exports = if plan.artifacts, do: [{"SYMPHONY_VALIDATION_OUTPUT_DIR", staging}], else: []
      {:ok, staging, cache_environment(plan.tools, namespace, staging) ++ exports}
    end
  end

  @spec command_environment([{String.t(), Path.t()}], String.t()) :: [{String.t(), Path.t()}]
  def command_environment(bindings, suite) do
    Enum.map(bindings, fn
      {"GOCACHE", base} -> {"GOCACHE", Path.join(base, ValidationReuse.digest(suite))}
      binding -> binding
    end)
  end

  @spec collect(plan(), Path.t() | nil, ValidationReceiptStore.t()) ::
          {:ok, ValidationReuse.digests() | nil} | {:error, term()}
  def collect(%{artifacts: nil}, _staging, _), do: {:ok, nil}

  def collect(%{artifacts: %{outputs: outputs}}, staging, store) do
    with true <- ValidationReceiptStore.private_directory?(staging),
         {:ok, names} <- File.ls(staging),
         true <- Enum.all?(outputs, &(&1 in names)) do
      Enum.reduce_while(outputs, {:ok, %{}}, &cache_output(&1, &2, staging, store))
    else
      _ -> {:error, :invalid_export}
    end
  end

  defp cache_output(name, {:ok, observed}, staging, store) do
    case ValidationReceiptStore.put_artifact(store, Path.join(staging, name)) do
      {:ok, digest} -> {:cont, {:ok, Map.put(observed, name, digest)}}
      error -> {:halt, error}
    end
  end

  defp artifact_settings?(nil), do: true

  defp artifact_settings?(%{staging_root: root, outputs: [_ | _] = outputs} = settings)
       when map_size(settings) == 2 and length(outputs) <= 32 do
    private_path?(root) and Enum.uniq(outputs) == outputs and Enum.all?(outputs, &artifact_name?/1)
  end

  defp artifact_settings?(_), do: false

  defp tool_settings?(nil), do: true
  defp tool_settings?(%{root: root, kind: kind} = config) when map_size(config) == 2 and kind in [:ccache, :go], do: private_path?(root)
  defp tool_settings?(_), do: false

  defp separate_roots?(_, nil, nil), do: true

  defp separate_roots?(%{launch: %{checkout: checkout}, receipt_store: %ValidationReceiptStore{root: receipts}}, artifacts, tools)
       when is_binary(checkout) do
    staging = if artifacts, do: artifacts.staging_root
    shared_tools = if tools, do: tools.root
    caches = Enum.reject([staging, shared_tools], &is_nil/1)
    separate?(staging, shared_tools) and Enum.all?(caches, &(separate?(&1, checkout) and separate?(&1, receipts)))
  end

  defp separate_roots?(_, _, _), do: false

  defp separate?(nil, _), do: true
  defp separate?(_, nil), do: true

  defp separate?(left, right) do
    with {:ok, [left_id | _] = left_chain} <- directory_chain(left),
         {:ok, [right_id | _] = right_chain} <- directory_chain(right) do
      left_id not in right_chain and right_id not in left_chain
    else
      _ -> false
    end
  end

  defp directory_chain(path) do
    with {:ok, id} <- directory_id(path), do: directory_chain(path, id, [])
  end

  defp directory_chain(path, id, seen) do
    # Let the filesystem resolve each actual parent, including through aliases.
    parent = path <> "/.."

    case directory_id(parent) do
      {:ok, ^id} -> {:ok, Enum.reverse([id | seen])}
      {:ok, parent_id} -> directory_chain(parent, parent_id, [id | seen])
      error -> error
    end
  end

  defp directory_id(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, inode: inode, major_device: major, minor_device: minor}} ->
        {:ok, {major, minor, inode}}

      _ ->
        :error
    end
  end

  defp temporary_directory(%{artifacts: %{staging_root: root}}, _), do: fresh_directory(root)
  defp temporary_directory(%{tools: %{kind: :go}}, namespace), do: fresh_directory(namespace)
  defp temporary_directory(_, _), do: {:ok, nil}

  defp fresh_directory(root) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    create_private(root, suffix, false)
  end

  defp tool_directory(nil, _namespace), do: {:ok, nil}
  defp tool_directory(%{root: root, kind: kind}, namespace), do: create_private(root, Atom.to_string(kind) <> "-" <> namespace, true)

  defp cache_environment(nil, _namespace, _staging), do: []
  defp cache_environment(%{kind: :ccache}, namespace, _staging), do: [{"CCACHE_DIR", namespace}]

  defp cache_environment(%{kind: :go}, namespace, staging),
    do: [{"GOCACHE", Path.join(staging, ".go-build")}, {"GOMODCACHE", Path.join(namespace, "modules")}]

  defp create_private(root, suffix, reuse?) do
    path = Path.join(root, suffix)

    with true <- private_path?(root),
         :ok <- mkdir(path, reuse?),
         :ok <- ensure_private_mode(path) do
      {:ok, path}
    else
      _ -> {:error, :invalid_cache_directory}
    end
  end

  defp mkdir(path, reuse?) do
    case File.mkdir(path) do
      {:error, :eexist} when reuse? -> :ok
      result -> result
    end
  end

  defp ensure_private_mode(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        if Bitwise.band(mode, 0o777) == 0o700, do: :ok, else: File.chmod(path, 0o700)

      _ ->
        {:error, :invalid_cache_directory}
    end
  end

  defp private_path?(path) when is_binary(path) do
    String.valid?(path) and not String.contains?(path, <<0>>) and Path.type(path) == :absolute and
      Path.expand(path) == path and ValidationReceiptStore.private_directory?(path)
  end

  defp private_path?(_), do: false

  defp artifact_name?(value) when is_binary(value) and byte_size(value) in 1..160,
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, value)

  defp artifact_name?(_), do: false

  defp digest(term), do: term |> :erlang.term_to_binary([:deterministic]) |> ValidationReuse.digest()
end
