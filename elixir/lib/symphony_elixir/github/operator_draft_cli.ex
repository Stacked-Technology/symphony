defmodule SymphonyElixir.GitHub.OperatorDraftCli do
  @moduledoc """
  Operator-owned GitHub CLI transport for a single pending batch draft.
  It never marks a PR ready, dispatches validation, or merges. The trusted
  pending-PR adapter must reserve its durable intent before the write. A
  writable transport is single-attempt; use a read-only instance on recovery.
  Keep the repository name stable during publishing because the CLI owns HTTP
  redirect behavior. Do not invoke this transport from a coding worker.
  """

  use GenServer

  alias SymphonyElixir.GitHub.{BranchName, ReleasePublisher, RequestLog}

  @env "/usr/bin/env"
  @max_output 1_048_576
  @headers ["-H", "Accept: application/vnd.github+json", "-H", "X-GitHub-Api-Version: 2022-11-28"]

  @type failure :: :out_of_scope | :already_attempted | :identity_unverified | :timeout | :unknown
  @type response :: {:ok, map() | list()} | {:error, failure()}
  @type transport :: (:get | :post, String.t(), map() | nil -> response())

  @doc """
  Start one client for the configured repository, target, candidate namespace,
  signed-in actor ID, base/head/tree SHAs, and absolute gh binary path.
  The supplied runner, if any, follows the bounded `SymphonyElixir.GitHub.OperatorCli.runner/0`
  contract. `:allow_create` defaults to false; `:timeout_ms` defaults to 5000.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Return the scoped PendingBatchPr callback."
  @spec transport(pid()) :: transport()
  def transport(client), do: fn method, path, body -> request(client, method, path, body) end

  @impl GenServer
  def init(opts) do
    with %{gh_path: gh} = config <- Map.new(opts),
         true <- valid_scope?(config),
         home = System.user_home(),
         true <- path?(home) and path?(gh),
         ms when is_integer(ms) and ms in 1..30_000 <- opts[:timeout_ms] || 5_000,
         runner when is_function(runner, 3) <- opts[:runner] || (&run_port/3),
         allow when is_boolean(allow) <- Keyword.get(opts, :allow_create, false) do
      {:ok, state(config, {home, gh, ms, runner, allow})}
    else
      _ -> {:stop, :invalid_operator_draft_cli_options}
    end
  end

  defp valid_scope?(%{repository: repo, target: target, candidate_namespace: namespace, actor_id: actor} = config) do
    is_integer(actor) and actor > 0 and repo?(repo) and branch_scope?(target, namespace) and snapshot?(config)
  end

  defp valid_scope?(_config), do: false

  defp branch_scope?(target, namespace) do
    BranchName.valid?(target) and BranchName.valid?(namespace) and target != namespace and
      not String.starts_with?(target, namespace <> "/")
  end

  defp snapshot?(%{base: base, head: head, tree: tree}), do: base != head and Enum.all?([base, head, tree], &sha?/1)
  defp snapshot?(_config), do: false

  defp state(config, {home, gh, ms, runner, allow}) do
    %{repository: repo, target: target, candidate_namespace: namespace, actor_id: actor} = config
    %{base: base, head: head} = config
    branch = namespace <> "/" <> head
    scope = "/repos/" <> repo
    pulls = scope <> "/pulls"

    %{
      actor: actor,
      post: pulls,
      body: draft_body(config, branch),
      reads:
        MapSet.new([
          pulls <> "?" <> ReleasePublisher.pulls_query(repo, branch, target),
          scope <> "/branches/" <> encode_branch(target),
          scope <> "/branches/" <> encode_branch(branch),
          scope <> "/git/commits/#{head}",
          scope <> "/compare/#{base}...#{head}?per_page=1"
        ]),
      argv: cli_args(home, gh),
      runner: runner,
      timeout: ms,
      writable: allow,
      attempted: false
    }
  end

  @impl GenServer
  def handle_call({:get, path, nil}, _from, state) do
    result = if MapSet.member?(state.reads, path), do: invoke(state, "GET", path, []), else: {:error, :out_of_scope}
    {:reply, result, state}
  end

  def handle_call({:post, path, body}, _from, %{post: path, body: body} = state) do
    cond do
      not state.writable ->
        {:reply, {:error, :out_of_scope}, state}

      state.attempted ->
        {:reply, {:error, :already_attempted}, state}

      true ->
        {:reply, post_as_owner(state, path, body), %{state | attempted: true}}
    end
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :out_of_scope}, state}

  defp post_as_owner(%{actor: actor} = state, path, body) do
    case invoke(state, "GET", "/user", []) do
      {:ok, %{"id" => ^actor}} -> invoke(state, "POST", path, draft_fields(body))
      {:error, :timeout} = error -> error
      _ -> {:error, :identity_unverified}
    end
  end

  defp request(client, method, path, body) do
    GenServer.call(client, {method, path, body}, :infinity)
  catch
    :exit, _ -> {:error, :unknown}
  end

  defp draft_body(%{repository: repo, target: target, base: base, head: head, tree: tree}, branch) do
    # The PendingBatchPr receipt uses the same versioned-by-domain intent.
    data = {:pending_batch_pr, repo, target, branch, base, head, tree}
    key = :crypto.hash(:sha256, :erlang.term_to_binary(data)) |> Base.encode16(case: :lower)

    %{
      "base" => target,
      "head" => branch,
      "title" => "Symphony batch #{String.slice(head, 0, 12)}",
      "body" => "<!-- symphony-pending-batch:#{key} -->\n\nPending admission for the exact combined candidate.",
      "draft" => true,
      "maintainer_can_modify" => false
    }
  end

  defp draft_fields(body) do
    strings = Enum.flat_map(~w(base head title body), &["--raw-field", "#{&1}=#{body[&1]}"])
    strings ++ ["--field", "draft=true", "--field", "maintainer_can_modify=false"]
  end

  defp cli_args(home, gh) do
    ["-i", "HOME=#{home}", "PATH=/usr/bin:/bin", "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", gh, "api", "--hostname", "github.com"]
  end

  defp invoke(state, method, path, fields) do
    args = state.argv ++ ["--method", method] ++ @headers ++ [path] ++ fields
    RequestLog.rest(:operator_draft_cli, method, path)

    case state.runner.(@env, args, state.timeout) do
      {:ok, data} when is_binary(data) and byte_size(data) <= @max_output ->
        case Jason.decode(data) do
          {:ok, body} when is_map(body) or is_list(body) -> {:ok, body}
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

  defp encode_branch(branch), do: URI.encode(branch, &URI.char_unreserved?/1)
  defp path?(path), do: is_binary(path) and String.starts_with?(path, "/") and not String.contains?(path, <<0>>)

  defp repo?(repo) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]*[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)
  end

  defp sha?(val), do: is_binary(val) and Regex.match?(~r/\A[0-9a-f]{40}\z/, val)
end
