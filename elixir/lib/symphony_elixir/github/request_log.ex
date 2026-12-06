defmodule SymphonyElixir.GitHub.RequestLog do
  @moduledoc false

  import Bitwise, only: [band: 2]
  require Logger

  @env "SYMPHONY_LOG_GITHUB_REQUESTS"
  @log :symphony_github_calls
  @wrap_files ~w(.1 .2 .3 .idx .siz)

  @spec configure(Path.t()) :: :ok
  def configure(directory) do
    :ok = close()

    if enabled?() do
      path = Path.join(directory, "github_calls.log")

      with {:ok, %File.Stat{type: :directory, mode: mode}} when band(mode, 0o077) == 0 <- File.lstat(directory),
           true <- Enum.all?(@wrap_files, &safe_file?(path <> &1)),
           {:ok, @log} <- open(path) do
        :ok
      else
        _ -> Logger.warning("GitHub call logging could not open its private rotating log")
      end
    end

    :ok
  end

  @spec close() :: :ok
  def close do
    _ = :disk_log.close(@log)
    :ok
  end

  @spec rest(atom(), String.t(), String.t()) :: :ok
  def rest(client, method, path) do
    if enabled?() do
      route = path |> String.split("?", parts: 2) |> hd() |> String.split("/", trim: true, parts: 8)
      {bucket, operation} = operation(route)
      log(client, bucket, method, operation)
    end

    :ok
  end

  @spec ready_graphql(:draft_identity | :mark_ready) :: :ok
  def ready_graphql(operation) when operation in [:draft_identity, :mark_ready] do
    if enabled?(), do: log(:operator_ready_cli, :graphql, "POST", operation)
    :ok
  end

  defp enabled?, do: System.get_env(@env) == "1"

  defp safe_file?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, links: 1}} -> true
      {:error, :enoent} -> true
      _ -> false
    end
  end

  defp open(path) do
    :disk_log.open(name: @log, file: String.to_charlist(path), type: :wrap, format: :external, size: {1_048_576, 3}, linkto: :none)
  end

  defp log(client, bucket, method, operation) do
    entry = "#{System.system_time(:second)} github_call client=#{client} bucket_hint=#{bucket} method=#{method} operation=#{operation}\n"
    :disk_log.balog(@log, entry)
  end

  defp operation(["graphql"]), do: {:graphql, :other}
  defp operation(["search", "code"]), do: {:code_search, :search}
  defp operation(["search" | _]), do: {:search, :search}
  defp operation(["user"]), do: {:core, :user}
  defp operation(["repos", _, _, "issues"]), do: {:core, :issue_list}
  defp operation(["repos", _, _, "issues", _]), do: {:core, :issue}
  defp operation(["repos", _, _, "issues", _, "comments"]), do: {:core, :issue_comments}
  defp operation(["repos", _, _, "pulls"]), do: {:core, :pull_list}
  defp operation(["repos", _, _, "pulls", _]), do: {:core, :pull}
  defp operation(["repos", _, _, "pulls", _, "merge"]), do: {:core, :pull_merge}
  defp operation(["repos", _, _, "actions", "runs" | _]), do: {:core, :actions_runs}
  defp operation(["repos", _, _, "branches", _]), do: {:core, :branch}
  defp operation(["repos", _, _, "branches", _, "protection"]), do: {:core, :branch_protection}
  defp operation(["repos", _, _, "git", "commits", _]), do: {:core, :git_commit}
  defp operation(["repos", _, _, "compare", _]), do: {:core, :compare}
  defp operation(_), do: {:other, :other}
end
