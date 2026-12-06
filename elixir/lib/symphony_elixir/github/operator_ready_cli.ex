defmodule SymphonyElixir.GitHub.OperatorReadyCli do
  @moduledoc """
  Owner-local GitHub CLI for one exact pending draft. The literal identity
  query establishes the node; only that node may receive the single approved
  mutation, after independently verifying the signed-in actor. The caller
  must own a durable phase claim and perform exact fresh REST readback.
  """
  use GenServer

  alias SymphonyElixir.GitHub.{BranchName, RequestLog}

  @env "/usr/bin/env"
  @max_output 1_048_576
  @query """
  query SymphonyDraftIdentity($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      nameWithOwner
      pullRequest(number: $number) {
        id number state isDraft baseRefName baseRefOid headRefName headRefOid
        author { ... on User { databaseId } }
        headRepository { nameWithOwner }
      }
    }
  }
  """

  @mutation """
  mutation SymphonyMarkExactDraftReady($id: ID!) {
    markPullRequestReadyForReview(input: {pullRequestId: $id}) {
      pullRequest { id isDraft }
    }
  }
  """

  @type transport :: (String.t(), map() -> {:ok, map()} | {:error, atom()})

  @doc """
  Start for an exact repository, target, candidate namespace, actor, PR
  number, and base/head/tree, with an absolute gh path. Default read-only;
  the durable claim owner alone should set `:allow_mark_ready`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Return the scoped GraphQL callback."
  @spec transport(pid()) :: transport()
  def transport(pid) do
    fn document, variables -> request(pid, document, variables) end
  end

  defp request(pid, document, variables) do
    GenServer.call(pid, {document, variables}, :infinity)
  catch
    :exit, _ -> {:error, :unknown}
  end

  @impl GenServer
  def init(opts) do
    config = Map.new(opts)

    with {:ok, vars} <- scope(config), {:ok, execution} <- execution(config) do
      {:ok, Map.merge(execution, %{scope: config, vars: vars, node: nil, attempted: false})}
    else
      _ -> {:stop, :invalid_operator_ready_cli_options}
    end
  end

  @impl GenServer
  def handle_call({@query, vars}, _, %{vars: vars} = state) do
    response = graphql(state, @query, vars)
    {:reply, response, %{state | node: exact_node(response, state.scope)}}
  end

  def handle_call({@mutation, %{"id" => id} = vars}, _, %{node: id, writable: true} = state)
      when is_binary(id) and map_size(vars) == 1 do
    if state.attempted do
      {:reply, {:error, :already_attempted}, state}
    else
      {:reply, mutate(state, vars), %{state | attempted: true}}
    end
  end

  def handle_call(_, _, state), do: {:reply, {:error, :out_of_scope}, state}

  defp scope(%{repository: repo, number: number, actor_id: actor} = config)
       when is_integer(number) and number in 1..2_147_483_647 and is_integer(actor) and actor > 0 do
    if repo?(repo) and snapshot?(config) do
      [owner, name] = String.split(repo, "/")
      {:ok, %{"owner" => owner, "name" => name, "number" => number}}
    else
      :error
    end
  end

  defp scope(_), do: :error

  defp snapshot?(%{target: target, candidate_namespace: ns, base: base, head: head, tree: tree}) do
    valid_branch_scope?(target, ns) and base != head and Enum.all?([base, head, tree], &sha?/1)
  end

  defp snapshot?(_), do: false

  defp valid_branch_scope?(target, ns) do
    BranchName.valid?(target) and BranchName.valid?(ns) and target != ns and
      not String.starts_with?(target, ns <> "/") and not String.starts_with?(ns, target <> "/")
  end

  defp execution(config) do
    home = System.user_home()
    gh = Map.get(config, :gh_path)
    timeout = Map.get(config, :timeout_ms, 5_000)
    runner = Map.get(config, :runner, &run_port/3)
    writable = Map.get(config, :allow_mark_ready, false)

    if path?(home) and path?(gh) and is_integer(timeout) and timeout in 1..30_000 and
         is_function(runner, 3) and is_boolean(writable) do
      argv = ["-i", "HOME=#{home}", "PATH=/usr/bin:/bin", "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", gh, "api", "--hostname", "github.com"]
      {:ok, %{argv: argv, runner: runner, timeout: timeout, writable: writable}}
    else
      :error
    end
  end

  defp exact_node({:ok, %{"data" => %{"repository" => wrapper}} = body}, scope) when not is_map_key(body, "errors") do
    %{repository: repo, target: target, number: number, actor_id: actor, head: head, base: base} = scope
    branch = "#{scope.candidate_namespace}/#{head}"

    case wrapper do
      %{
        "nameWithOwner" => ^repo,
        "pullRequest" => %{
          "id" => id,
          "number" => ^number,
          "state" => "OPEN",
          "isDraft" => true,
          "baseRefName" => ^target,
          "baseRefOid" => ^base,
          "headRefName" => ^branch,
          "headRefOid" => ^head,
          "author" => %{"databaseId" => ^actor},
          "headRepository" => %{"nameWithOwner" => ^repo}
        }
      }
      when is_binary(id) ->
        if byte_size(id) in 1..256 and Regex.match?(~r/\A[A-Za-z0-9_\-+\/=]+\z/, id), do: id

      _ ->
        nil
    end
  end

  defp exact_node(_, _), do: nil

  defp mutate(%{scope: %{actor_id: actor}} = state, vars) do
    RequestLog.rest(:operator_ready_cli, "GET", "/user")

    case invoke(state, ["--method", "GET", "/user"]) do
      {:ok, %{"id" => ^actor}} -> graphql(state, @mutation, vars)
      {:error, :timeout} = timeout -> timeout
      _ -> {:error, :identity_unverified}
    end
  end

  defp graphql(state, document, vars) do
    fields = Enum.flat_map(Enum.sort(vars), &variable_args/1)
    RequestLog.ready_graphql(if(document == @query, do: :draft_identity, else: :mark_ready))
    invoke(state, ["--method", "POST", "graphql", "--raw-field", "query=#{document}" | fields])
  end

  defp variable_args({key, value}) when is_integer(value), do: ["--field", "#{key}=#{value}"]
  defp variable_args({key, value}), do: ["--raw-field", "#{key}=#{value}"]

  defp invoke(state, args) do
    case state.runner.(@env, state.argv ++ args, state.timeout) do
      {:ok, data} when is_binary(data) and byte_size(data) <= @max_output ->
        case Jason.decode(data) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, :unknown}
        end

      {:error, :timeout} ->
        {:error, :timeout}

      _ ->
        {:error, :unknown}
    end
  catch
    _, _ -> {:error, :unknown}
  end

  defp run_port(executable, argv, timeout) do
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, :stderr_to_stdout, cd: "/", args: argv])
    collect(port, System.monotonic_time(:millisecond) + timeout, [], 0)
  end

  defp collect(port, deadline, chunks, size) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} when remaining > 0 and size + byte_size(data) <= @max_output ->
        collect(port, deadline, [data | chunks], size + byte_size(data))

      {^port, {:data, _}} ->
        stop_port(port, if(remaining == 0, do: :timeout, else: :unknown))

      {^port, {:exit_status, 0}} when remaining > 0 ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:exit_status, _}} ->
        {:error, if(remaining == 0, do: :timeout, else: :unknown)}
    after
      remaining ->
        stop_port(port, :timeout)
    end
  end

  defp stop_port(port, reason) do
    send(port, {self(), :close})
    {:error, reason}
  end

  defp path?(value), do: is_binary(value) and String.starts_with?(value, "/") and not String.contains?(value, <<0>>)
  defp repo?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)
  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
