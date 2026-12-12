defmodule SymphonyElixir.WorkTime do
  @moduledoc """
  Writes optional, local timing receipts for observed Codex turns.
  """

  require Logger
  alias SymphonyElixir.Workflow

  @issue_detail_fields [
    # Keep provider-internal references and payloads out of the receipt.
    :description,
    :priority,
    :state,
    :branch_name,
    :url,
    :assignee_id,
    :blocked_by,
    :labels,
    :created_at,
    :updated_at
  ]

  @type timer :: nil | {Path.t(), DateTime.t(), integer(), boolean()}

  @spec start(Path.t() | nil, boolean()) :: timer()
  def start(nil, _include_details), do: nil

  def start(dir, include_details) when is_binary(dir) do
    workflow_dir = Workflow.workflow_file_path() |> Path.expand() |> Path.dirname()
    {Path.expand(dir, workflow_dir), DateTime.utc_now(), System.monotonic_time(:millisecond), include_details}
  end

  @spec finish(timer(), map(), String.t(), String.t(), term()) :: :ok
  def finish(nil, _issue, _thread_id, _turn_id, _result), do: :ok

  def finish({dir, started_at, tick, include_details}, issue, thread_id, turn_id, result) do
    case outcome(result) do
      nil ->
        :ok

      name ->
        receipt = %{
          schema_version: 1,
          issue_id: Map.get(issue, :id),
          issue_identifier: Map.get(issue, :identifier),
          issue_title: Map.get(issue, :title),
          thread_id: thread_id,
          turn_id: turn_id,
          started_at: DateTime.to_iso8601(started_at),
          ended_at: DateTime.to_iso8601(DateTime.utc_now()),
          active_ms: max(0, System.monotonic_time(:millisecond) - tick),
          outcome: name
        }

        key = :crypto.hash(:sha256, Jason.encode!([thread_id, turn_id])) |> Base.encode16(case: :lower)
        persist(dir, key, with_issue_details(receipt, issue, include_details))
    end
  end

  # Syncing a file alone does not persist the directory entry created by File.ln/2.
  @doc false
  @spec sync_directory(Path.t()) :: :ok | {:error, atom()}
  def sync_directory(path) do
    with {:ok, dir} <- :file.open(String.to_charlist(path), [:read, :raw, :directory]) do
      try do
        :file.sync(dir)
      after
        :file.close(dir)
      end
    end
  end

  defp with_issue_details(receipt, issue, true), do: Map.put(receipt, :issue_details, Map.take(issue, @issue_detail_fields))
  defp with_issue_details(receipt, _issue, _disabled), do: receipt

  defp outcome({:ok, :turn_completed, "failed"}), do: "failed"
  defp outcome({:ok, :turn_completed, "interrupted"}), do: "cancelled"
  defp outcome({:ok, :turn_completed, _status}), do: "completed"
  defp outcome({:error, {:turn_failed, _}}), do: "failed"
  defp outcome({:error, {:turn_cancelled, _}}), do: "cancelled"
  defp outcome({:error, {:approval_required, _}}), do: "approval_required"
  defp outcome(_), do: nil

  defp persist(dir, key, receipt) do
    final = Path.join(dir, key <> ".json")
    tmp = Path.join(dir, "." <> key <> "-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> ".tmp")

    result =
      with :ok <- File.mkdir_p(dir),
           :ok <- File.write(tmp, "", [:exclusive]) do
        try do
          with :ok <- File.chmod(tmp, 0o600),
               :ok <- File.write(tmp, Jason.encode_to_iodata!(receipt), [:sync]),
               :ok <- File.ln(tmp, final),
               do: sync_directory(dir)
        after
          File.rm(tmp)
        end
      end

    case result do
      :ok ->
        :ok

      {:error, :eexist} ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not write a Codex turn timing receipt: #{inspect(reason)}")
        :ok
    end
  end
end
