defmodule SymphonyElixir.Linear.Archiver do
  @moduledoc "Archives old terminal Linear issues independently of agent scheduling."

  use GenServer
  require Logger
  alias SymphonyElixir.Config
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.WorkTime

  @endpoint "https://api.linear.app/graphql"
  @period_ms :timer.minutes(5)
  @types ["completed", "canceled"]
  @done_list """
  query SymphonyArchiveCandidatesDone($project: String!, $state: ID!, $cutoff: DateTimeOrDuration!, $after: String) {
    issues(first: 50, after: $after, includeArchived: false, filter: {
      project: {slugId: {eq: $project}},
      state: {id: {eq: $state}},
      completedAt: {lte: $cutoff}
    }) {
      nodes { id }
      pageInfo { hasNextPage endCursor }
    }
  }
  """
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
      id identifier createdAt startedAt archivedAt completedAt canceledAt
      stateHistory(last: 1) { nodes { stateId startedAt endedAt } }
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
    with {:ok, %{tracker: tracker, agent: agent}} <- Config.settings(),
         tracker = Map.put(tracker, :time_dir, agent.work_time_log_dir),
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
         {:ok, {ids, valid?}} <- candidates(list_reader(gql, tracker), project, cutoff, nil, %{}, {MapSet.new(), true}) do
      {archived, result} = archive_candidates(ids, gql, tracker, cutoff)
      finish_poll(tracker, now, result, if(valid?, do: MapSet.size(ids)), archived)
    else
      false -> finish_poll(tracker, now, {:error, :missing_token})
      {:error, _} = error -> finish_poll(tracker, now, error)
    end
  end

  def sweep(%{kind: "linear", archive_after_minutes: minutes} = tracker, _key, now, _request)
      when is_integer(minutes) and minutes > 0,
      do: finish_poll(tracker, now, {:error, :unsupported_scope})

  def sweep(_tracker, _key, _now, _request), do: :ok

  defp request(query, vars, tracker), do: Client.graphql(query, vars, tracker_settings: tracker)

  defp candidates(gql, project, cutoff, cursor, seen, ids) do
    vars = %{project: project, cutoff: DateTime.to_iso8601(cutoff), after: cursor}

    with {:ok, %{"data" => %{"issues" => %{"nodes" => nodes, "pageInfo" => info}}} = result}
         when is_list(nodes) <- gql.(vars),
         true <- no_errors?(result) do
      ids =
        Enum.reduce(nodes, ids, fn
          %{"id" => id}, {set, valid?} when is_binary(id) and id != "" -> {MapSet.put(set, id), valid?}
          _, {set, _} -> {set, false}
        end)

      next_page(info, gql, project, cutoff, seen, ids)
    else
      _ -> {:error, :list_failed}
    end
  end

  defp list_reader(gql, %{archive_done_state_id: state}) when is_binary(state),
    do: fn vars -> gql.(@done_list, Map.put(vars, :state, state)) end

  defp list_reader(gql, _tracker), do: fn vars -> gql.(@list, vars) end

  defp next_page(%{"hasNextPage" => false}, _gql, _project, _cutoff, _seen, ids), do: {:ok, ids}

  defp next_page(%{"hasNextPage" => true, "endCursor" => next}, gql, project, cutoff, seen, ids)
       when is_binary(next) and next != "" do
    if Map.has_key?(seen, next),
      do: {:error, :invalid_cursor},
      else: candidates(gql, project, cutoff, next, Map.put(seen, next, true), ids)
  end

  defp next_page(_, _, _, _, _, _), do: {:error, :invalid_cursor}

  defp archive_candidates(ids, gql, tracker, cutoff) do
    {count, result} =
      Enum.reduce_while(ids, {0, :ok}, fn id, {count, result} = progress ->
        case check_and_archive(gql, id, tracker, cutoff) do
          :skip -> {:cont, progress}
          :ok when count < 24 -> {:cont, {count + 1, result}}
          :ok -> {:halt, {count + 1, result}}
          {:error, :receipt_unavailable} = error -> {:cont, {count, error}}
          {:error, _} = error -> {:halt, {count, error}}
        end
      end)

    if count > 0, do: Logger.info("Archived #{count} terminal Linear issues")
    {count, result}
  end

  # A separate, replaceable observation. It cannot authorize an archive or
  # substitute for a durable per-issue interval.
  defp finish_poll(tracker, now, result, candidates \\ nil, archived \\ 0)

  defp finish_poll(%{archive_done_state_id: state, time_dir: dir}, now, result, candidates, archived)
       when is_binary(state) and state != "" and is_binary(dir) and dir != "" do
    status =
      case {result, candidates} do
        {:ok, 0} -> "verified_empty"
        {:ok, n} when is_integer(n) -> "checked"
        _ -> "failed"
      end

    data = Jason.encode!(%{checked_at: DateTime.to_iso8601(now), status: status, candidate_count: candidates, archived_count: archived})
    _ = publish_poll(Path.expand(dir, Path.dirname(SymphonyElixir.Workflow.workflow_file_path())), data)
    result
  end

  defp finish_poll(_, _, result, _, _), do: result

  defp publish_poll(dir, data) do
    path = Path.join(dir, ".archive-poll")
    temp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with true <- real_directory?(dir),
         {:ok, %File.Stat{mode: mode, uid: owner}} when Bitwise.band(mode, 0o777) == 0o700 <- File.lstat(dir),
         true <- replaceable?(path, owner),
         :ok <- File.write(temp, "", [:exclusive]) do
      try do
        with :ok <- File.chmod(temp, 0o600),
             :ok <- File.write(temp, data, [:sync]),
             :ok <- File.rename(temp, path),
             do: WorkTime.sync_directory(dir)
      after
        File.rm(temp)
      end
    end
  end

  defp real_directory?(path) do
    parent = Path.dirname(path)
    (parent == path or real_directory?(parent)) and match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
  end

  defp replaceable?(path, owner) do
    case File.lstat(path) do
      {:error, :enoent} -> true
      {:ok, %File.Stat{type: :regular, links: 1, uid: ^owner, mode: mode}} -> Bitwise.band(mode, 0o777) == 0o600
      _ -> false
    end
  end

  defp check_and_archive(gql, id, tracker, cutoff) do
    with {:ok, %{"data" => %{"issue" => issue}} = result} <- gql.(@check, %{id: id}),
         true <- no_errors?(result) do
      case Map.get(tracker, :archive_done_state_id) do
        nil -> archive_terminal(gql, issue, id, tracker.project_slug, cutoff)
        state -> archive_done(gql, issue, {id, tracker.project_slug, state}, cutoff, Map.get(tracker, :time_dir))
      end
    else
      _ -> {:error, :check_failed}
    end
  end

  defp archive_terminal(gql, issue, id, project, cutoff) do
    if eligible?(issue, id, project, cutoff), do: archive(gql, id), else: :skip
  end

  # Use the current interval, including manual completions. A previous Done
  # interval or historical completedAt can never establish uninterrupted time.
  defp archive_done(
         gql,
         %{
           "id" => id,
           "identifier" => identifier,
           "archivedAt" => nil,
           "project" => %{"slugId" => project},
           "children" => %{"nodes" => []},
           "state" => %{"id" => state, "type" => "completed"},
           "stateHistory" => %{"nodes" => [%{"stateId" => state, "startedAt" => entered, "endedAt" => nil}]}
         } = issue,
         {id, project, state},
         cutoff,
         dir
       )
       when is_binary(identifier) and is_binary(state) and state != "" do
    with true <- before_cutoff?(entered, cutoff) and before_cutoff?(issue["completedAt"], cutoff),
         :ok <- preserve_interval(dir, issue, entered),
         {:ok, %{"data" => %{"issue" => ^issue}} = fresh} <- gql.(@check, %{id: id}),
         true <- no_errors?(fresh) do
      archive(gql, id)
    else
      {:error, :receipt_unavailable} = error -> error
      _ -> :skip
    end
  end

  defp archive_done(_, _, _, _, _), do: :skip

  defp preserve_interval(dir, issue, entered) when is_binary(dir) and dir != "" do
    folder = Path.join(Path.expand(dir, Path.dirname(SymphonyElixir.Workflow.workflow_file_path())), "intervals")
    key = :crypto.hash(:sha256, Jason.encode!([issue["id"], entered])) |> Base.encode16(case: :lower)
    final = Path.join(folder, key <> ".json")
    temp = final <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    record = issue |> Map.take(~w(id identifier createdAt startedAt completedAt state project)) |> Map.put("doneSince", entered)
    data = Jason.encode!(record)

    try do
      with :ok <- File.mkdir_p(folder),
           :ok <- File.write(temp, "", [:exclusive]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- File.write(temp, data, [:sync]),
           result when result in [:ok, {:error, :eexist}] <- File.ln(temp, final),
           {:ok, %File.Stat{type: :regular}} <- File.lstat(final),
           {:ok, ^data} <- File.read(final),
           :ok <- WorkTime.sync_directory(folder),
           :ok <- WorkTime.sync_directory(Path.dirname(folder)) do
        :ok
      else
        _ -> {:error, :receipt_unavailable}
      end
    after
      File.rm(temp)
    end
  end

  defp preserve_interval(_, _, _), do: {:error, :receipt_unavailable}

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
