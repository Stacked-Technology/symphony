defmodule SymphonyElixir.GitHub.OperatorCli do
  @moduledoc """
  A GitHub CLI transport for one trusted operator's pull request merge intent.

  Construct this outside coding workers. Each instance is scoped to one
  repository, target, PR number, and candidate head. The operator must verify
  admission and review first, then durably reserve the write before creating a
  client with `:allow_merge` enabled. Never create another writable client to
  repeat an uncertain write: use a read-only client to reconcile it instead.
  The local CLI's existing GitHub login is used without moving its credentials.
  Keep the repository name stable while the trusted operator is making a write:
  this transport scopes arguments but does not implement its own HTTP redirect policy.
  """

  use GenServer

  alias SymphonyElixir.GitHub.{BranchName, RequestLog}

  @env "/usr/bin/env"
  @max_output 1_048_576
  @headers ["-H", "Accept: application/vnd.github+json", "-H", "X-GitHub-Api-Version: 2022-11-28"]

  @type response :: {:ok, map()} | {:error, :out_of_scope | :already_attempted | :timeout | :unknown}
  @type runner :: (String.t(), [String.t()], pos_integer() -> {:ok, binary()} | {:error, :timeout | :unknown})
  @type transport :: (:get | :put, String.t(), map() | nil -> response())

  @doc """
  Start an operator-only client with `:repository`, `:target`, `:number`,
  `:head`, and an absolute `:gh_path`. `:allow_merge` defaults to false.
  `:mode` defaults to `:squash`. In `:merge`, also supply the exact `:base`
  SHA; the only additional read is that base and head's capped compare.
  `:timeout_ms` bounds each network call and defaults to 5 seconds.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Return the exact scoped transport callable for CheckedMerge."
  @spec transport(pid()) :: transport()
  def transport(client), do: fn method, path, body -> request(client, method, path, body) end

  @impl GenServer
  def init(opts) do
    with %{repository: repo, target: target, number: number, head: head, gh_path: gh} <- Map.new(opts),
         true <- repo?(repo) and BranchName.valid?(target) and sha?(head),
         true <- is_integer(number) and number > 0 and path?(gh),
         home when is_binary(home) <- System.user_home(),
         true <- path?(home),
         ms when is_integer(ms) and ms in 1..30_000 <- opts[:timeout_ms] || 5_000,
         runner when is_function(runner, 3) <- opts[:runner] || (&run_port/3),
         allow when is_boolean(allow) <- Keyword.get(opts, :allow_merge, false),
         {:ok, mode, base} <- merge_mode(opts, head) do
      scope = "/repos/" <> repo
      pr = "#{scope}/pulls/#{number}"
      segment = URI.encode(target, &URI.char_unreserved?/1)
      branch = "#{scope}/branches/" <> segment
      rules = "#{scope}/rules/branches/" <> segment

      {:ok,
       %{
         repository: repo,
         target: target,
         number: number,
         head: head,
         mode: Atom.to_string(mode),
         pr: pr,
         merge: pr <> "/merge",
         scope: scope,
         reads: pinned_reads(mode, scope, pr, branch, rules, base, head),
         rules: rules,
         merge_read: nil,
         argv: cli_args(home, gh),
         runner: runner,
         timeout: ms,
         writable: allow,
         attempted: false
       }}
    else
      _ -> {:stop, :invalid_operator_cli_options}
    end
  end

  @impl GenServer
  def handle_call({:get, path, nil}, _from, state) do
    if MapSet.member?(state.reads, path) or (is_binary(path) and path == state.merge_read) do
      result = invoke(state, "GET", path, [])
      {:reply, result, remember_verified_merge(state, path, result)}
    else
      {:reply, {:error, :out_of_scope}, state}
    end
  end

  def handle_call({:put, path, body}, _from, %{merge: path, head: head, mode: mode} = state) do
    cond do
      not state.writable or body != %{"sha" => head, "merge_method" => mode} ->
        {:reply, {:error, :out_of_scope}, state}

      state.attempted ->
        {:reply, {:error, :already_attempted}, state}

      true ->
        # The coordinator already made its durable claim; never retry a PUT
        # from this process even if DNS, network, output, or exit was ambiguous.
        result = invoke(state, "PUT", path, ["-f", "sha=#{head}", "-f", "merge_method=#{mode}"])
        {:reply, result, %{state | attempted: true}}
    end
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :out_of_scope}, state}

  defp merge_mode(opts, head) do
    case Keyword.get(opts, :mode, :squash) do
      :squash ->
        {:ok, :squash, nil}

      :merge ->
        base = opts[:base]
        if sha?(base) and base != head, do: {:ok, :merge, base}, else: :error

      _ ->
        :error
    end
  end

  defp pinned_reads(mode, scope, pr, branch, rules, base, head) do
    reads = MapSet.new([pr, branch, branch <> "/protection", rules, "#{scope}/git/commits/#{head}"])

    if mode == :merge do
      MapSet.put(reads, "#{scope}/compare/#{base}...#{head}?per_page=1")
    else
      reads
    end
  end

  defp request(client, method, path, body) do
    GenServer.call(client, {method, path, body}, :infinity)
  catch
    :exit, _ -> {:error, :unknown}
  end

  defp remember_verified_merge(%{pr: path, repository: repo, target: target, number: number, head: head} = state, path, result) do
    case result do
      {:ok,
       %{
         "state" => "closed",
         "merged" => true,
         "number" => ^number,
         "base" => %{"ref" => ^target, "repo" => %{"full_name" => ^repo}},
         "head" => %{"sha" => ^head, "repo" => %{"full_name" => ^repo}},
         "merge_commit_sha" => commit
       }} ->
        %{state | merge_read: verified_commit_path(state.scope, commit)}

      _ ->
        %{state | merge_read: nil}
    end
  end

  defp remember_verified_merge(state, _path, _result), do: state

  defp verified_commit_path(scope, sha), do: if(sha?(sha), do: "#{scope}/git/commits/#{sha}")

  defp cli_args(home, gh) do
    # Keep the usual macOS keychain and the user's default GH configuration.
    # Do not pass GH_TOKEN, GITHUB_TOKEN, GH_CONFIG_DIR, proxies, or login-shell
    # state. The working directory is also outside any candidate repository.
    ["-i", "HOME=#{home}", "PATH=/usr/bin:/bin", "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", gh, "api", "--hostname", "github.com"]
  end

  defp invoke(state, method, path, fields) do
    args = state.argv ++ ["--method", method] ++ @headers ++ [path] ++ fields
    RequestLog.rest(:operator_cli, method, path)

    case state.runner.(@env, args, state.timeout) do
      {:ok, data} when is_binary(data) and byte_size(data) <= @max_output ->
        decode_response(data, method == "GET" and path == state.rules)

      {:error, :timeout} ->
        {:error, :timeout}

      _ ->
        {:error, :unknown}
    end
  rescue
    _ -> {:error, :unknown}
  catch
    _, _ -> {:error, :unknown}
  end

  defp decode_response(data, allow_array) do
    case Jason.decode(data) do
      {:ok, body} when is_map(body) -> {:ok, body}
      {:ok, body} when allow_array and is_list(body) -> {:ok, body}
      _ -> {:error, :unknown}
    end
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

  defp path?(path), do: is_binary(path) and String.starts_with?(path, "/") and not String.contains?(path, <<0>>)

  defp repo?(repo) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]*[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)
  end

  defp sha?(val), do: is_binary(val) and Regex.match?(~r/\A[0-9a-f]{40}\z/, val)
end
