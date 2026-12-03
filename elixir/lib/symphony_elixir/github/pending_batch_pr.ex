defmodule SymphonyElixir.GitHub.PendingBatchPr do
  @moduledoc """
  Reconcile one pending GitHub draft per immutable candidate source branch.

  This operator-side adapter does not admit checks, mark a PR ready, or merge.
  Enable it only in a repository whose workflows hold expensive checks until
  the separate admission step, including on the draft PR-opened event. The
  trusted owner must reserve the candidate namespace and keep its refs
  immutable through admission. Draft creation is not a statement that a moving
  target was validated; the admission owner must read it again. Attributed
  merge commits require a pinned immutable base-to-head ancestry comparison.
  """

  use GenServer

  alias SymphonyElixir.GitHub.{BranchName, ReleasePublisher}

  @journal __MODULE__
  @page_size 100

  @type snapshot :: %{repository: String.t(), target: String.t(), base: String.t(), head: String.t(), tree: String.t()}
  @type status :: :awaiting_admission | :stale_target | :closed
  @type draft :: %{number: pos_integer(), url: String.t(), draft: boolean(), target_head: String.t(), status: status()}
  @type result :: {:ok, draft()} | {:error, :rejected | :unknown | :stale_target}

  @doc """
  Start the single trusted operator for this durable journal. Its scoped
  `:request` callback takes method, full GitHub API path and optional body.
  Reads must be fresh and complete; the callback must bound request duration,
  pin the GitHub hostname/identity and never retry a write.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Open a draft once or return the unique authoritative matching PR."
  @spec open(pid(), snapshot()) :: result()
  def open(client, snapshot) do
    GenServer.call(client, {:open, snapshot}, :infinity)
  catch
    :exit, _ -> {:error, :unknown}
  end

  @impl GenServer
  def init(opts) do
    with %{repository: repo, target: target, candidate_namespace: namespace} = config <- Map.new(opts),
         %{actor_id: actor, journal: journal, request: request} <- config,
         true <- repository?(repo) and BranchName.valid?(target) and BranchName.valid?(namespace),
         false <- target == namespace or String.starts_with?(target, namespace <> "/"),
         true <- is_integer(actor) and actor > 0 and is_function(request, 3),
         true <- is_binary(journal) and Path.type(journal) == :absolute,
         {:ok, @journal} <- :dets.open_file(@journal, file: String.to_charlist(journal), type: :set, repair: false) do
      {:ok, Map.drop(config, [:journal])}
    else
      _ -> {:stop, :invalid_pending_batch_pr_options}
    end
  end

  @impl GenServer
  def handle_call({:open, snapshot}, _from, state), do: {:reply, scoped_open(state, snapshot), state}

  @impl GenServer
  def terminate(_reason, _state), do: :dets.close(@journal)

  defp scoped_open(%{repository: repo, target: target} = state, snapshot) do
    with %{repository: ^repo, target: ^target, base: base, head: head, tree: tree}
         when map_size(snapshot) == 5 <- snapshot,
         true <- Enum.all?([base, head, tree], &sha?/1) and base != head do
      branch = state.candidate_namespace <> "/" <> head
      key = intent_key(snapshot, branch)
      body = draft_body(snapshot, branch, key)
      slot = {repo, branch}
      query = "/pulls?" <> ReleasePublisher.pulls_query(repo, branch, target)
      reconcile(state, snapshot, body, {slot, key}, query)
    else
      _ -> {:error, :rejected}
    end
  end

  defp reconcile(state, snapshot, body, {slot, key} = intent, query) do
    case {lookup_intent(slot), request(state, :get, query, nil)} do
      {:not_claimed, {:ok, []}} -> create_once(state, snapshot, body, intent, query)
      {{:claimed, ^key}, {:ok, [pr]}} -> describe_pr(state, snapshot, body, pr)
      _ -> {:error, :unknown}
    end
  end

  defp create_once(state, snapshot, body, {slot, key}, query) do
    %{base: base, target: target} = snapshot

    with :ok <- verify_candidate(state, snapshot, body["head"]),
         {:ok, target_head} <- branch_head(state, target),
         :ok <- require_current_target(base, target_head),
         true <- :dets.insert_new(@journal, {slot, key}),
         :ok <- :dets.sync(@journal) do
      # A lost response may still have accepted the draft. Look it up once;
      # even a missing result does not release the durable claim for retry.
      _ = request(state, :post, "/pulls", body)

      case request(state, :get, query, nil) do
        {:ok, [pr]} -> describe_pr(state, snapshot, body, pr)
        _ -> {:error, :unknown}
      end
    else
      {:error, :stale_target} = error -> error
      _ -> {:error, :unknown}
    end
  end

  defp verify_candidate(state, %{base: base, head: head, tree: tree}, branch) do
    with {:ok, ^head} <- branch_head(state, branch),
         {:ok, %{"sha" => ^head, "tree" => %{"sha" => ^tree}, "parents" => parents}} <-
           request(state, :get, "/git/commits/#{head}", nil),
         :ok <- verify_ancestry(state, base, head, parents),
         {:ok, ^head} <- branch_head(state, branch) do
      :ok
    end
  end

  defp verify_ancestry(_state, base, _head, [%{"sha" => base}]), do: :ok

  defp verify_ancestry(state, base, head, [_, _ | _] = parents) when is_integer(length(parents)) do
    with true <- Enum.all?(parents, &valid_parent?(&1, head)),
         {:ok,
          %{
            "status" => "ahead",
            "ahead_by" => ahead,
            "behind_by" => 0,
            "base_commit" => %{"sha" => ^base},
            "merge_base_commit" => %{"sha" => ^base}
          }}
         when is_integer(ahead) and ahead > 0 <- request(state, :get, "/compare/#{base}...#{head}?per_page=1", nil) do
      :ok
    end
  end

  defp verify_ancestry(_state, _base, _head, _parents), do: {:error, :unknown}

  defp valid_parent?(%{"sha" => parent}, head), do: sha?(parent) and parent != head
  defp valid_parent?(_parent, _head), do: false

  defp describe_pr(state, snapshot, body, pr) do
    %{repository: repo, target: target, base: base, head: head} = snapshot
    %{actor_id: actor} = state

    with %{
           "number" => number,
           "state" => status,
           "draft" => draft,
           "body" => marker,
           "user" => %{"id" => ^actor},
           "base" => %{"ref" => ^target, "sha" => observed_base, "repo" => %{"full_name" => ^repo}},
           "head" => %{"ref" => branch, "sha" => ^head, "repo" => %{"full_name" => ^repo}}
         }
         when is_integer(number) and number > 0 and status in ["open", "closed"] and is_boolean(draft) <- pr,
         true <- marker == body["body"] and branch == body["head"] and sha?(observed_base),
         :ok <- current_candidate(state, status, branch, head),
         {:ok, target_head} <- branch_head(state, target) do
      {:ok,
       %{
         number: number,
         url: "https://github.com/#{repo}/pull/#{number}",
         draft: draft,
         target_head: target_head,
         status: pending_status(status, target_head, observed_base, base)
       }}
    else
      _ -> {:error, :unknown}
    end
  end

  defp current_candidate(_state, "closed", _branch, _head), do: :ok

  defp current_candidate(state, "open", branch, head) do
    with {:ok, ^head} <- branch_head(state, branch), do: :ok
  end

  defp pending_status("closed", _head, _observed, _base), do: :closed
  defp pending_status("open", base, base, base), do: :awaiting_admission
  defp pending_status("open", _head, _observed, _base), do: :stale_target

  defp branch_head(state, branch) do
    with {:ok, %{"name" => ^branch, "commit" => %{"sha" => commit}}} <-
           request(state, :get, "/branches/" <> URI.encode(branch, &URI.char_unreserved?/1), nil),
         true <- sha?(commit) do
      {:ok, commit}
    else
      _ -> {:error, :unknown}
    end
  end

  defp require_current_target(base, base), do: :ok
  defp require_current_target(_base, _target), do: {:error, :stale_target}

  defp lookup_intent(slot) do
    case :dets.lookup(@journal, slot) do
      [] -> :not_claimed
      [{^slot, key}] -> {:claimed, key}
    end
  end

  defp intent_key(snapshot, branch) do
    %{repository: repo, target: target, base: base, head: head, tree: tree} = snapshot
    intent = {:pending_batch_pr, repo, target, branch, base, head, tree}
    :crypto.hash(:sha256, :erlang.term_to_binary(intent)) |> Base.encode16(case: :lower)
  end

  defp draft_body(snapshot, branch, key) do
    %{
      "base" => snapshot.target,
      "head" => branch,
      "title" => "Symphony batch #{String.slice(snapshot.head, 0, 12)}",
      "body" => "<!-- symphony-pending-batch:#{key} -->\n\nPending admission for the exact combined candidate.",
      "draft" => true,
      "maintainer_can_modify" => false
    }
  end

  defp request(state, method, path, body) do
    case state.request.(method, "/repos/" <> state.repository <> path, body) do
      {:ok, records} when is_list(records) and length(records) >= @page_size -> {:error, :unknown}
      result -> result
    end
  catch
    _, _ -> {:error, :unknown}
  end

  defp repository?(repo) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]*[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)
  end

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
