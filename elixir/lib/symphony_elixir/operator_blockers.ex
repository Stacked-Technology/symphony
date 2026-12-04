defmodule SymphonyElixir.OperatorBlockers do
  @moduledoc "Private, host-local journal for blockers that need operator triage."

  import Bitwise, only: [band: 2]
  alias SymphonyElixir.PathSafety

  @name "symphony_report_blocker"
  @categories ~w(authentication permission decision dependency environment other)
  @id ~r/\A[0-9a-f]{32}\z/
  @safe_summary ~r/\A[[:alnum:] _.,?!()\/-]{1,180}\z/u

  @spec tool_name() :: String.t()
  def tool_name, do: @name

  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => @name,
      "description" =>
        "Pause this issue for operator triage without submitting it. Use only after doing independent work. Give one short plain-language action; never include secrets, codes, links, or logs.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "category" => %{"type" => "string", "enum" => @categories},
          "action" => %{"type" => "string", "maxLength" => 180}
        },
        "required" => ["category", "action"],
        "additionalProperties" => false
      }
    }
  end

  @spec parse(term()) :: {:ok, map()} | :error
  def parse(%{"category" => category, "action" => action} = report)
      when map_size(report) == 2 and category in @categories and is_binary(action) do
    if String.valid?(action) and Regex.match?(@safe_summary, action) and String.trim(action) != "",
      do: {:ok, %{category: category, action: String.trim(action)}},
      else: :error
  end

  def parse(_), do: :error

  @spec open(String.t(), String.t()) :: {:ok, String.t(), map()} | {:error, atom()}
  def open(path, workspace) do
    with {:ok, dir} <- PathSafety.canonicalize(path),
         {:ok, root} <- PathSafety.canonicalize(workspace),
         true <- dir != root and not String.starts_with?(dir, root <> "/"),
         {:ok, %File.Stat{type: :directory, mode: mode}} <- File.lstat(dir),
         true <- band(mode, 0o077) == 0,
         {:ok, names} <- File.ls(dir) do
      load(dir, names)
    else
      _ -> {:error, :invalid_blocker_directory}
    end
  end

  defp load(dir, names) do
    Enum.reduce_while(names, {:ok, dir, %{}}, fn name, {:ok, _, records} ->
      case read_record(dir, name) do
        {:ok, record} -> {:cont, {:ok, dir, Map.put(records, record.issue_id, record)}}
        :ignore -> {:cont, {:ok, dir, records}}
        :error -> {:halt, {:error, :invalid_blocker_record}}
      end
    end)
  end

  defp read_record(dir, name) do
    id = Path.rootname(name, ".json")

    if name == id <> ".json" and Regex.match?(@id, id) do
      file = Path.join(dir, name)

      with {:ok, %File.Stat{type: :regular, size: size, mode: mode}} <- File.lstat(file),
           true <- size <= 4096 and band(mode, 0o077) == 0,
           {:ok, raw} <- File.read(file),
           {:ok, %{"blocker_id" => ^id, "issue_id" => issue_id, "identifier" => identifier, "category" => category, "action" => action, "blocked_at" => at}} <- Jason.decode(raw),
           true <- is_binary(issue_id) and is_binary(identifier) and is_binary(at),
           {:ok, report} <- parse(%{"category" => category, "action" => action}),
           {:ok, timestamp, _} <- DateTime.from_iso8601(at) do
        {:ok, Map.merge(report, %{blocker_id: id, issue_id: issue_id, identifier: identifier, blocked_at: timestamp})}
      else
        _ -> :error
      end
    else
      :ignore
    end
  end

  @spec put(String.t(), String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def put(dir, issue_id, identifier, %{category: category, action: action}) do
    id = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

    record = %{
      blocker_id: id,
      issue_id: issue_id,
      identifier: identifier,
      category: category,
      action: action,
      blocked_at: DateTime.utc_now()
    }

    final = Path.join(dir, id <> ".json")
    temp = final <> ".new"

    try do
      with :ok <- File.write(temp, Jason.encode!(record), [:exclusive, :sync]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- File.rename(temp, final) do
        {:ok, record}
      end
    after
      File.rm(temp)
    end
  end

  @spec cleared?(String.t() | nil, map()) :: boolean()
  def cleared?(dir, %{blocker_id: id}) when is_binary(dir) do
    # A failed directory read is not an operator resolution.
    case File.ls(dir) do
      {:ok, names} -> (id <> ".json") not in names
      _ -> false
    end
  end

  def cleared?(_, _), do: false

  @spec discard(String.t() | nil, map() | nil) :: :ok | {:error, term()}
  def discard(dir, %{blocker_id: id}) when is_binary(dir) do
    case File.rm(Path.join(dir, id <> ".json")) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  def discard(_, _), do: :ok
end
