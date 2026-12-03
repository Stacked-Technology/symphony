defmodule SymphonyElixir.GitHub.ReleasePublisher do
  @moduledoc """
  Opt-in GitHub publisher for `SymphonyElixir.ReleaseCoordinator`.

  Start in a trusted runtime with `:repository`, `:target`, `:candidate_namespace`,
  `:actor_id`, an absolute `:journal` path, and `:transport` as `{module, context}`.
  Pass the publisher PID as the coordinator's publisher context. Candidate refs
  must already be present at `<candidate_namespace>/<full head SHA>`. The only
  GitHub write is a normal pull request from that ref into the configured target.

  Keep the journal on durable storage with a single owner and preserve it across
  restarts. A durable claim precedes the POST. Once claimed, a ref can only be
  reconciled by reading GitHub, even if a crash preceded the POST or the response
  was lost. The identity, ref guard, journal and transport belong to a runtime
  outside the coding workers.
  """

  use GenServer

  alias SymphonyElixir.ReleaseCoordinator

  @behaviour ReleaseCoordinator.Publisher
  @journal __MODULE__
  @page_size 100

  defmodule Transport do
    @moduledoc """
    Trusted, bounded GitHub I/O and ref exclusion.

    `request/4` uses authenticated TLS to `api.github.com`, a pinned REST API
    version and the configured actor. Disable redirects, caching and POST
    retries. Return the whole requested page or an error. Bound the entire
    observation and publication to fit the coordinator's call deadline.

    `with_frozen_refs/4` must ensure the named refs are protected from changes
    by all writers while the callback runs and until any dispatched POST can no
    longer take effect. Run the callback at most once, synchronously, in the
    calling process. If exclusion or its lifetime cannot be established, return
    `{:error, :unknown}` without running the callback. Reading the refs or
    locking only this publisher does not supply this guarantee. GitHub's create
    pull request endpoint takes refs and has no expected-SHA precondition.
    """

    @callback request(term(), :get | :post, String.t(), map() | nil) ::
                {:ok, non_neg_integer(), term()} | {:error, term()}
    @callback with_frozen_refs(term(), String.t(), %{String.t() => String.t()}, (-> ReleaseCoordinator.result())) ::
                ReleaseCoordinator.result()
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl ReleaseCoordinator.Publisher
  def current_snapshot(publisher, candidate), do: GenServer.call(publisher, {:snapshot, candidate})

  @impl ReleaseCoordinator.Publisher
  def publish(publisher, request), do: GenServer.call(publisher, {:publish, request})

  @impl GenServer
  def init(opts) do
    settings = Map.new(opts)

    with %{repository: repo, target: target, candidate_namespace: namespace, actor_id: actor} <- settings,
         %{transport: {module, _}, journal: path} <- settings,
         true <- repository?(repo) and branch?(target) and branch?(namespace),
         false <- target == namespace or String.starts_with?(target, namespace <> "/"),
         true <- is_integer(actor) and actor > 0 and transport?(module),
         true <- is_binary(path) and Path.type(path) == :absolute do
      case :dets.open_file(@journal, file: String.to_charlist(path), type: :set, repair: false) do
        {:ok, @journal} -> {:ok, Map.delete(settings, :journal)}
        {:error, _} -> {:stop, :release_journal_unavailable}
      end
    else
      _ -> {:stop, :invalid_github_release_options}
    end
  end

  @impl GenServer
  def handle_call({:snapshot, candidate}, _from, state) do
    {:reply, safe_call(fn -> observe(state, candidate) end), state}
  end

  def handle_call({:publish, request}, _from, state) do
    {:reply, safe_call(fn -> publish_request(state, request) end), state}
  end

  @impl GenServer
  def format_status(status), do: Map.drop(status, [:state, :message, :log])

  defp observe(state, %{repository: repo, target: target, base: base, head: head} = candidate) when map_size(candidate) == 4 do
    with true <- repo == state.repository and target == state.target and sha?(base) and sha?(head),
         :ok <- check_branch(state, target, base),
         :ok <- check_branch(state, candidate_ref(state, head), head),
         {:ok, %{"sha" => ^head, "tree" => %{"sha" => tree}}} <- get(state, "/git/commits/#{head}"),
         true <- sha?(tree) || {:error, :unknown} do
      {:ok, Map.put(candidate, :tree, tree)}
    else
      false -> {:error, :rejected}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unknown}
    end
  end

  defp observe(_state, _candidate), do: {:error, :rejected}

  defp check_branch(state, branch, expected) do
    case get(state, "/branches/" <> URI.encode(branch, &URI.char_unreserved?/1)) do
      {:ok, %{"name" => ^branch, "protected" => true, "commit" => %{"sha" => ^expected}}} -> :ok
      {:ok, %{"name" => ^branch, "protected" => false}} -> {:error, :rejected}
      {:ok, %{"name" => ^branch, "commit" => %{"sha" => actual}}} -> branch_mismatch(actual, expected)
      _ -> {:error, :unknown}
    end
  end

  defp branch_mismatch(actual, expected) do
    if sha?(actual) and actual != expected, do: {:error, :stale}, else: {:error, :unknown}
  end

  defp publish_request(state, %{idempotency_key: key, snapshot: snapshot, validation: receipt}) do
    with %{repository: repo, target: target, base: base, head: head, tree: tree} <- snapshot,
         true <- map_size(snapshot) == 5 and repo == state.repository and target == state.target,
         true <- Enum.all?([base, head, tree], &sha?/1),
         candidate = Map.delete(snapshot, :tree),
         true <- key == publication_key(snapshot) and accepted_receipt?(receipt, candidate) do
      with_publication_scope(state, snapshot, candidate, key)
    else
      _ -> {:error, :rejected}
    end
  end

  defp publish_request(_state, _request), do: {:error, :rejected}

  defp with_publication_scope(state, snapshot, candidate, key) do
    %{repository: repo, target: target, base: base, head: head} = snapshot
    branch = candidate_ref(state, head)
    {module, context} = state.transport
    callback = fn -> reconcile_snapshot(state, candidate, snapshot, request_body(snapshot, branch, key)) end
    module.with_frozen_refs(context, repo, %{target => base, branch => head}, callback)
  end

  defp reconcile_snapshot(state, candidate, snapshot, body) do
    case observe(state, candidate) do
      {:ok, ^snapshot} -> reconcile(state, body, snapshot)
      {:ok, _other} -> {:error, :stale}
      error -> error
    end
  end

  defp accepted_receipt?(%{candidate: candidate, outcome: :passed, key: key, attempt: attempt, evidence: evidence}, candidate) do
    Enum.all?([key, attempt, evidence], &(is_binary(&1) and byte_size(&1) > 0))
  end

  defp accepted_receipt?(_receipt, _candidate), do: false

  defp publication_key(%{repository: repo, target: target, base: base, head: head, tree: tree}) do
    # PR #17's key is independent of the validation attempt and receipt.
    intent = {:release_publication, repo, target, base, head, tree}
    :crypto.hash(:sha256, :erlang.term_to_binary(intent)) |> Base.encode16(case: :lower)
  end

  @doc false
  @spec fixture_body(ReleaseCoordinator.snapshot(), String.t()) :: map()
  def fixture_body(snapshot, branch), do: request_body(snapshot, branch, publication_key(snapshot))

  @doc false
  @spec pulls_query(String.t(), String.t(), String.t()) :: String.t()
  def pulls_query(repo, branch, target) do
    [owner, _repo] = String.split(repo, "/", parts: 2)
    URI.encode_query(state: "all", head: "#{owner}:#{branch}", base: target, per_page: @page_size)
  end

  defp request_body(snapshot, branch, key) do
    %{
      "base" => snapshot.target,
      "head" => branch,
      "title" => "Release #{snapshot.head}",
      "body" => "Symphony release #{key}\n\nBase `#{snapshot.base}`\nHead `#{snapshot.head}`\nTree `#{snapshot.tree}`",
      "maintainer_can_modify" => false
    }
  end

  defp reconcile(state, body, snapshot) do
    branch = body["head"]
    query = pulls_query(state.repository, branch, snapshot.target)

    case get(state, "/pulls?" <> query) do
      {:ok, []} -> create_once(state, body, snapshot, {state.repository, branch})
      {:ok, [pr]} -> confirm_pr(state, body, snapshot, pr)
      _ -> {:error, :unknown}
    end
  end

  defp create_once(state, body, snapshot, slot) do
    with true <- :dets.insert_new(@journal, {slot, :claimed}),
         :ok <- :dets.sync(@journal),
         {:ok, 201, pr} <- request(state, :post, "/pulls", body) do
      confirm_pr(state, body, snapshot, pr)
    else
      _ -> {:error, :unknown}
    end
  end

  defp confirm_pr(state, body, snapshot, %{
         "number" => number,
         "state" => status,
         "body" => text,
         "user" => %{"id" => actor},
         "base" => %{"sha" => base, "ref" => target, "repo" => %{"full_name" => repo}},
         "head" => %{"sha" => head, "ref" => branch, "repo" => %{"full_name" => repo}}
       })
       when is_integer(number) and number > 0 and status in ["open", "closed"] do
    scope = {actor, repo, target, base, head}
    expected = {state.actor_id, snapshot.repository, snapshot.target, snapshot.base, snapshot.head}

    if scope == expected and branch == body["head"] and text == body["body"] do
      {:ok, "https://github.com/#{repo}/pull/#{number}"}
    else
      {:error, :unknown}
    end
  end

  defp confirm_pr(_state, _body, _snapshot, _pr), do: {:error, :unknown}

  defp get(state, path) do
    case request(state, :get, path, nil) do
      {:ok, 200, body} -> {:ok, body}
      _ -> {:error, :unknown}
    end
  end

  defp request(state, method, path, body) do
    {module, context} = state.transport
    module.request(context, method, "/repos/" <> state.repository <> path, body)
  end

  defp safe_call(callback) do
    callback.()
  catch
    _, _ -> {:error, :unknown}
  end

  defp candidate_ref(state, head), do: state.candidate_namespace <> "/" <> head

  defp transport?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :request, 4) and
      function_exported?(module, :with_frozen_refs, 4)
  end

  defp repository?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]*[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)
  defp branch?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_-]*(?:\/[A-Za-z0-9_][A-Za-z0-9_-]*)*\z/, value)
  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
