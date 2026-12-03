defmodule SymphonyElixir.Linear.Archiver do
  @moduledoc "Archives old terminal Linear issues independently of agent scheduling."

  use GenServer
  require Logger
  alias SymphonyElixir.Config
  alias SymphonyElixir.Linear.Client

  @endpoint "https://api.linear.app/graphql"
  @period_ms :timer.minutes(5)
  @types ["completed", "canceled"]
  @list """
  query SymphonyArchiveCandidates($project: String!, $cutoff: DateTimeOrDuration!, $after: String) {
    issues(first: 50, after: $after, includeArchived: false, filter: {
      project: {slugId: {eq: $project}},
      or: [
        {state: {type: {eq: "completed"}}, completedAt: {lte: $cutoff}},
        {state: {type: {eq: "canceled"}}, canceledAt: {lte: $cutoff}}
      ]
    }) {
      nodes { id }
      pageInfo { hasNextPage endCursor }
    }
  }
  """
  @check """
  query SymphonyArchiveCheck($id: String!) {
    issue(id: $id) {
      id archivedAt completedAt canceledAt
      project { slugId }
      state { id type }
      children(first: 1, includeArchived: true) { nodes { id } }
      history(first: 50, orderBy: createdAt) {
        nodes { createdAt fromStateId toStateId }
        pageInfo { hasNextPage }
      }
    }
  }
  """
  @archive """
  mutation SymphonyArchiveTerminal($id: String!) {
    issueArchive(id: $id, trash: false) { success entity { id archivedAt } }
  }
  """

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.send_after(self(), :sweep, @period_ms)
    {:ok, Keyword.get(opts, :api_key)}
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted)

  @impl true
  def handle_info(:sweep, key) do
    with {:ok, %{tracker: tracker}} <- Config.settings(),
         :ok <- sweep(tracker, key, DateTime.utc_now(), &request/3) do
      :ok
    else
      _ -> Logger.warning("Linear archival sweep could not be verified; will recheck")
    end

    Process.send_after(self(), :sweep, @period_ms)
    {:noreply, key}
  end

  @doc false
  @spec sweep(map(), String.t() | nil, DateTime.t(), function()) :: :ok | {:error, atom()}
  def sweep(
        %{kind: "linear", archive_after_minutes: minutes, endpoint: @endpoint, project_slug: project} = tracker,
        key,
        now,
        request
      )
      when is_integer(minutes) and minutes > 0 and is_binary(project) and project != "" do
    token = key || tracker.api_key
    cutoff = DateTime.add(now, -60 * minutes, :second)
    gql = fn query, vars -> request.(query, vars, %{tracker | api_key: token}) end

    with true <- is_binary(token) and token != "",
         {:ok, ids} <- candidates(gql, project, cutoff, nil, MapSet.new(), MapSet.new()) do
      archive_candidates(ids, gql, project, cutoff)
    else
      false -> {:error, :missing_token}
      {:error, _} = error -> error
    end
  end

  def sweep(%{kind: "linear", archive_after_minutes: minutes}, _key, _now, _request)
      when is_integer(minutes) and minutes > 0,
      do: {:error, :unsupported_scope}

  def sweep(_tracker, _key, _now, _request), do: :ok

  defp request(query, vars, tracker), do: Client.graphql(query, vars, tracker_settings: tracker)

  defp candidates(gql, project, cutoff, cursor, seen, ids) do
    vars = %{project: project, cutoff: DateTime.to_iso8601(cutoff), after: cursor}

    with {:ok, %{"data" => %{"issues" => %{"nodes" => nodes, "pageInfo" => info}}} = result}
         when is_list(nodes) <- gql.(@list, vars),
         true <- no_errors?(result) do
      ids =
        Enum.reduce(nodes, ids, fn
          %{"id" => id}, acc when is_binary(id) -> MapSet.put(acc, id)
          _, acc -> acc
        end)

      next_page(info, gql, project, cutoff, seen, ids)
    else
      _ -> {:error, :list_failed}
    end
  end

  defp next_page(%{"hasNextPage" => false}, _gql, _project, _cutoff, _seen, ids), do: {:ok, ids}

  defp next_page(%{"hasNextPage" => true, "endCursor" => next}, gql, project, cutoff, seen, ids)
       when is_binary(next) and next != "" do
    if MapSet.member?(seen, next),
      do: {:error, :invalid_cursor},
      else: candidates(gql, project, cutoff, next, MapSet.put(seen, next), ids)
  end

  defp next_page(_, _, _, _, _, _), do: {:error, :invalid_cursor}

  defp archive_candidates(ids, gql, project, cutoff) do
    Enum.reduce_while(ids, 0, fn id, count ->
      case check_and_archive(gql, id, project, cutoff) do
        :skip -> {:cont, count}
        :ok when count < 24 -> {:cont, count + 1}
        :ok -> {:halt, count + 1}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      count when is_integer(count) ->
        if count > 0, do: Logger.info("Archived #{count} terminal Linear issues")
        :ok

      error ->
        error
    end
  end

  defp check_and_archive(gql, id, project, cutoff) do
    with {:ok, %{"data" => %{"issue" => issue}} = result} <- gql.(@check, %{id: id}),
         true <- no_errors?(result) do
      if eligible?(issue, id, project, cutoff), do: archive(gql, id), else: :skip
    else
      _ -> {:error, :check_failed}
    end
  end

  # Linear's archive mutation cascades to sub-issues. Only mutate leaves.
  defp eligible?(
         %{
           "id" => id,
           "archivedAt" => nil,
           "project" => %{"slugId" => project},
           "state" => %{"id" => state, "type" => type},
           "children" => %{"nodes" => []},
           "history" => %{"nodes" => history, "pageInfo" => page}
         } = issue,
         id,
         project,
         cutoff
       )
       when type in @types and is_binary(state) and is_list(history) do
    timestamp = issue[if(type == "completed", do: "completedAt", else: "canceledAt")]
    transition = Enum.find(history, &(is_map(&1) and (is_binary(&1["fromStateId"]) or is_binary(&1["toStateId"]))))

    with true <- before_cutoff?(timestamp, cutoff) do
      case transition do
        %{"toStateId" => ^state, "createdAt" => entered} -> before_cutoff?(entered, cutoff)
        nil -> page == %{"hasNextPage" => false}
        _ -> false
      end
    end
  end

  defp eligible?(_, _, _, _), do: false

  defp before_cutoff?(value, cutoff) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, timestamp, _} -> DateTime.compare(timestamp, cutoff) in [:eq, :lt]
      _ -> false
    end
  end

  defp before_cutoff?(_, _), do: false

  defp archive(gql, id) do
    with {:ok, %{"data" => %{"issueArchive" => %{"success" => true, "entity" => entity}}} = result} <-
           gql.(@archive, %{id: id}),
         true <- no_errors?(result) do
      case entity do
        %{"id" => ^id, "archivedAt" => archived} when is_binary(archived) -> :ok
        nil -> verify_archived(gql, id)
        _ -> {:error, :archive_not_verified}
      end
    else
      _ -> {:error, :archive_failed}
    end
  end

  defp verify_archived(gql, id) do
    with {:ok, %{"data" => %{"issue" => %{"id" => ^id, "archivedAt" => archived}}} = result}
         when is_binary(archived) <- gql.(@check, %{id: id}),
         true <- no_errors?(result) do
      :ok
    else
      _ -> {:error, :archive_not_verified}
    end
  end

  defp no_errors?(response), do: Map.get(response, "errors", []) == []
end
