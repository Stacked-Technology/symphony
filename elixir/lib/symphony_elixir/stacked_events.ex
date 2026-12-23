defmodule SymphonyElixir.StackedEvents do
  @moduledoc """
  Optional private lifecycle relay. Only opaque worker identities and bounded statuses
  are emitted. Disk-spooled delivery remains outside the agent supervisor.
  """
  use GenServer
  require Logger

  @interval 30_000
  @max_batch 20
  @events ~w(symphony.worker_completed symphony.worker_blocked symphony.capacity_available)

  def child_specs(nil), do: []
  def child_specs(opts) when is_list(opts), do: [{__MODULE__, opts}]
  def child_specs(_), do: []

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def worker(event, issue_id, entry) when event in [:completed, :blocked] do
    if valid_id?(issue_id) and match?(%DateTime{}, entry[:started_at]) do
      identity = hash([issue_id, DateTime.to_iso8601(entry.started_at)])

      send_event("symphony.worker_#{event}", identity, %{
        issue_id: issue_id,
        worker_id: identity,
        status: Atom.to_string(event)
      })
    end

    :ok
  end

  def capacity(before, after_state) do
    if is_integer(before.max_concurrent_agents) and is_integer(after_state.max_concurrent_agents) and
         map_size(before.running) >= before.max_concurrent_agents and
         map_size(after_state.running) < after_state.max_concurrent_agents do
      cohort = before.running |> Enum.map(fn {id, e} -> [id, e[:started_at]] end) |> Enum.sort()
      identity = hash([before.max_concurrent_agents, after_state.max_concurrent_agents, cohort])
      send_event("symphony.capacity_available", identity, %{worker_id: identity, status: "available"})
    end

    :ok
  end

  defp valid_id?(id), do: is_binary(id) and byte_size(id) <= 128 and Regex.match?(~r/^[A-Za-z0-9_-]+$/, id)
  defp hash(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)

  defp send_event(event, identity, data) do
    if Process.whereis(__MODULE__) do
      GenServer.cast(
        __MODULE__,
        {:event,
         %{
           event: event,
           id: "symphony:#{hash([event, identity])}",
           occurred_at: DateTime.utc_now() |> DateTime.to_iso8601(),
           data: data
         }}
      )
    end

    :ok
  end

  @impl true
  def init(opts) do
    url = Keyword.get(opts, :url, "")
    secret = Keyword.get(opts, :secret)
    path = Keyword.get(opts, :spool)

    if valid_url?(url) and valid_secret?(secret) and prepare_spool(path) do
      Process.send_after(self(), :flush, 0)
      {:ok, %{url: url, secret: secret, spool: path}}
    else
      Logger.warning("Stacked event relay disabled: invalid configuration")
      :ignore
    end
  end

  defp valid_url?(url) when is_binary(url) do
    match?(%URI{scheme: "https", host: host, path: "/ingest/symphony", userinfo: nil, query: nil, fragment: nil} when is_binary(host) and host != "", URI.parse(url))
  end

  defp valid_url?(_), do: false
  defp valid_secret?(secret), do: is_binary(secret) and byte_size(secret) >= 32

  defp prepare_spool(path) do
    is_binary(path) and Path.type(path) == :absolute and File.mkdir_p(path) == :ok and File.chmod(path, 0o700) == :ok
  end

  @impl true
  def format_status(status), do: Map.update(status, :state, %{}, &Map.delete(&1, :secret))

  @impl true
  def handle_cast({:event, event}, state) do
    with true <- event.event in @events,
         true <- Regex.match?(~r/^symphony:[a-f0-9]{64}$/, event.id),
         {:ok, body} <- Jason.encode(event),
         true <- byte_size(body) <= 2048,
         :ok <- persist(state.spool, event.id, body) do
      :ok
    else
      _ -> Logger.warning("Stacked event spool write failed")
    end

    {:noreply, state}
  end

  @doc false
  def persist(spool, "symphony:" <> id, body) do
    path = Path.join(spool, id <> ".json")

    if File.exists?(path) do
      :ok
    else
      temp = path <> ".tmp"
      with :ok <- File.write(temp, body, [:binary, :sync]), :ok <- File.chmod(temp, 0o600), do: File.rename(temp, path)
    end
  end

  @impl true
  def handle_info(:flush, state) do
    case File.ls(state.spool) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(~r/^[a-f0-9]{64}\.json$/, &1))
        |> Enum.sort()
        |> Enum.take(@max_batch)
        |> Enum.each(fn name -> flush_file(Path.join(state.spool, name), &send_body(state, &1)) end)

      _ ->
        Logger.warning("Stacked event spool unavailable")
    end

    Process.send_after(self(), :flush, @interval)
    {:noreply, state}
  end

  @doc false
  def flush_file(path, send) do
    with {:ok, body} <- File.read(path),
         true <- byte_size(body) <= 2048,
         true <- send.(body) do
      File.rm(path)
    end

    :ok
  end

  @doc false
  def signed_headers(secret, timestamp, body) do
    signature = :crypto.mac(:hmac, :sha256, secret, "#{timestamp}.#{body}") |> Base.encode16(case: :lower)
    [{"content-type", "application/json"}, {"x-stacked-timestamp", to_string(timestamp)}, {"x-stacked-signature", "sha256=" <> signature}]
  end

  @doc false
  def send_body(state, body, post \\ &Req.post/2) do
    case post.(state.url,
           body: body,
           headers: signed_headers(state.secret, System.system_time(:second), body),
           retry: false,
           redirect: false,
           raw: true,
           compressed: false,
           into: fn {:data, _}, pair -> {:cont, pair} end,
           receive_timeout: 5_000,
           connect_options: [timeout: 2_000]
         ) do
      {:ok, %{status: status}} when status in 200..299 -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
