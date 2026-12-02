defmodule SymphonyElixir.GitHub.AdmissionProvider do
  @moduledoc """
  GitHub.com workflow-dispatch adapter for the opt-in admission coordinator.

  Trusted application config `:github_admission` maps exact repository names to
  a transport module, workflow ID, protected branch and pinned workflow SHA,
  dispatcher actor ID, and nonempty required jobs (`name => ubuntu label`).
  The transport must use authenticated TLS to api.github.com, pin REST version
  2026-03-10, bound all requests, and never retry a dispatch POST or forward
  credentials to another origin.

  The pinned workflow must accept `intent`, `pull_request`, `expected_head` and
  `expected_base`, and use the run name `Symphony <intent> <head> <base>`. It must
  recheck same-repo PRs and the exact current base/head before testing the exact
  candidate. The file also needs to exist on the default branch for GitHub to
  accept dispatch. Every job that can execute candidate code must use standard
  hosted Ubuntu without secrets, write tokens or privileged runners. A trusted
  identity must control the dispatch credential. Freeze the trusted workflow
  ref independently for the integration: protection and a SHA read do not make
  ref-based dispatch atomic against a later ref update. Runner labels supplement,
  but cannot replace, auditing the pinned workflow.

  The REST API does not offer a dispatch idempotency key or prove an absent run.
  Missing, duplicate, truncated, or otherwise uncertain results hold the lease;
  this adapter never returns `:missing`. Only original attempt 1 is eligible.
  The bounded one-page lookup intentionally fails closed on saturated histories.
  Remote publication still needs an independent current-base check.
  """

  @behaviour SymphonyElixir.Admission.Provider

  @page_size 100
  @labels ["ubuntu-latest", "ubuntu-24.04"]

  defmodule Transport do
    @moduledoc "Injected authenticated, bounded GitHub REST transport."

    @callback request(:get | :post, String.t(), map() | nil) ::
                {:ok, non_neg_integer(), term()} | {:error, term()}
  end

  @impl true
  def qualify(candidate) do
    with {:ok, config} <- configured(candidate),
         {:ok, _number} <- qualified_pr(candidate, config) do
      :ready
    else
      result -> result
    end
  end

  @impl true
  def dispatch(key, candidate) do
    with true <- valid_intent?(key),
         {:ok, config} <- configured(candidate),
         {:ok, number} <- qualified_pr(candidate, config),
         {:ok, 200, %{"workflow_run_id" => run}} when is_integer(run) and run > 0 <-
           post(config, workflow_path(candidate, config) <> "/dispatches", dispatch_inputs(key, candidate, config, number)) do
      {:accepted, attempt_id(run)}
    else
      _ -> :unknown
    end
  end

  @impl true
  def observe(key, candidate) do
    with true <- valid_intent?(key),
         {:ok, config} <- configured(candidate),
         {:ok, id} <- find_run(config, key, candidate),
         {:ok, run} <- get(config, run_path(candidate, id)),
         true <- valid_run?(run, config, key, candidate, id) do
      receipt_result(run, config, key, candidate, id)
    else
      _ -> :unknown
    end
  end

  defp configured(%{repository: repo, target: target, head: head, base: base}) do
    configs = Application.get_env(:symphony_elixir, :github_admission, %{})

    with true <- Regex.match?(~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/, repo) and valid_branch?(target),
         true <- valid_sha?(head) and valid_sha?(base),
         {:ok, config} <- Map.fetch(configs, repo),
         %{transport: transport, jobs: jobs} <- config,
         %{workflow_id: id, workflow_branch: branch, workflow_sha: sha, actor_id: actor} <- config,
         true <- is_atom(transport) and positive_integer?(id) and positive_integer?(actor),
         true <- branch != target and valid_branch?(branch) and valid_sha?(sha) and valid_jobs?(jobs) do
      {:ok, config}
    else
      _ -> :rejected
    end
  end

  defp qualified_pr(candidate, config) do
    with :current <- target_base(candidate, config),
         :trusted <- trusted_branch(candidate, config),
         {:ok, prs} when is_list(prs) and length(prs) < @page_size <-
           get(config, repo_path(candidate) <> "/commits/#{candidate.head}/pulls?per_page=#{@page_size}"),
         true <- Enum.all?(prs, &pr_shape?/1),
         [number] <- for(%{"number" => n} = pr <- prs, valid_pr?(pr, candidate), do: n),
         {:ok, pr} <- get(config, repo_path(candidate) <> "/pulls/#{number}"),
         true <- valid_pr?(pr, candidate) and pr["number"] == number,
         :current <- target_base(candidate, config) do
      {:ok, number}
    else
      result when result in [:stale, :rejected] -> result
      [] -> :waiting
      _ -> :unknown
    end
  end

  defp target_base(candidate, config) do
    case get(config, repo_path(candidate) <> "/branches/" <> URI.encode_www_form(candidate.target)) do
      {:ok, %{"name" => name, "commit" => %{"sha" => sha}}} when name == candidate.target ->
        cond do
          sha == candidate.base -> :current
          valid_sha?(sha) -> :stale
          true -> :unknown
        end

      _ ->
        :unknown
    end
  end

  defp trusted_branch(candidate, config) do
    branch = URI.encode_www_form(config.workflow_branch)

    case get(config, repo_path(candidate) <> "/branches/" <> branch) do
      {:ok, %{"name" => name, "commit" => %{"sha" => sha}, "protected" => true}}
      when name == config.workflow_branch and sha == config.workflow_sha ->
        :trusted

      {:ok, %{"name" => name, "commit" => %{"sha" => sha}, "protected" => protected}}
      when name == config.workflow_branch and is_boolean(protected) ->
        if valid_sha?(sha), do: :rejected, else: :unknown

      _ ->
        :unknown
    end
  end

  defp pr_shape?(%{
         "state" => state,
         "draft" => draft,
         "number" => number,
         "head" => %{"sha" => head, "repo" => %{"full_name" => head_repo}},
         "base" => %{"sha" => base, "ref" => target, "repo" => %{"full_name" => base_repo}}
       }) do
    state in ["open", "closed"] and is_boolean(draft) and positive_integer?(number) and
      valid_sha?(head) and valid_sha?(base) and is_binary(target) and is_binary(head_repo) and is_binary(base_repo)
  end

  defp pr_shape?(_pr), do: false

  defp valid_pr?(
         %{
           "state" => "open",
           "draft" => false,
           "number" => number,
           "head" => %{"sha" => head, "repo" => %{"full_name" => repo}},
           "base" => %{"sha" => base, "ref" => target, "repo" => %{"full_name" => repo}}
         },
         %{head: head, base: base, target: target, repository: repo}
       ),
       do: positive_integer?(number)

  defp valid_pr?(_pr, _candidate), do: false

  defp dispatch_inputs(key, candidate, config, number) do
    %{
      "ref" => config.workflow_branch,
      "inputs" => %{
        "intent" => key,
        "pull_request" => Integer.to_string(number),
        "expected_head" => candidate.head,
        "expected_base" => candidate.base
      }
    }
  end

  defp find_run(config, key, candidate) do
    query = URI.encode_query(%{event: "workflow_dispatch", branch: config.workflow_branch, per_page: @page_size})
    title = title(key, candidate)

    with {:ok, %{"total_count" => count, "workflow_runs" => runs}}
         when is_integer(count) and is_list(runs) and count == length(runs) and count < @page_size <-
           get(config, workflow_path(candidate, config) <> "/runs?" <> query),
         [run] <- Enum.filter(runs, &named?(&1, "display_title", title)),
         %{"id" => id} when is_integer(id) and id > 0 <- run do
      {:ok, id}
    else
      _ -> :unknown
    end
  end

  defp valid_run?(run, config, key, candidate, id) when is_map(run) do
    expected = %{
      "id" => id,
      "run_attempt" => 1,
      "workflow_id" => config.workflow_id,
      "event" => "workflow_dispatch",
      "display_title" => title(key, candidate),
      "head_sha" => config.workflow_sha,
      "head_branch" => config.workflow_branch
    }

    Map.take(run, Map.keys(expected)) == expected and run_owner?(run, config, candidate.repository)
  end

  defp valid_run?(_run, _config, _key, _candidate, _id), do: false

  defp run_owner?(
         %{
           "repository" => %{"full_name" => repo},
           "head_repository" => %{"full_name" => repo},
           "actor" => %{"id" => actor},
           "triggering_actor" => %{"id" => actor}
         },
         %{actor_id: actor},
         repo
       ),
       do: true

  defp run_owner?(_run, _config, _repo), do: false

  defp receipt_result(%{"status" => "completed", "conclusion" => "success"}, config, key, candidate, id) do
    with true <- successful_jobs?(config, candidate, id),
         {:ok, _number} <- qualified_pr(candidate, config) do
      finished(key, candidate, id, :passed)
    else
      result when result in [:stale, :rejected] -> finished(key, candidate, id, :failed)
      _ -> :unknown
    end
  end

  defp receipt_result(%{"status" => "completed", "conclusion" => result}, _config, key, candidate, id)
       when result in ["failure", "cancelled", "timed_out", "startup_failure"] do
    finished(key, candidate, id, :failed)
  end

  defp receipt_result(%{"status" => status}, _config, _key, _candidate, id)
       when status in ["requested", "waiting", "pending", "queued", "in_progress"] do
    {:running, attempt_id(id)}
  end

  defp receipt_result(_run, _config, _key, _candidate, _id), do: :unknown

  defp successful_jobs?(config, candidate, id) do
    case get(config, run_path(candidate, id) <> "/attempts/1/jobs?per_page=#{@page_size}") do
      {:ok, %{"total_count" => count, "jobs" => jobs}}
      when is_integer(count) and is_list(jobs) and count == length(jobs) and count < @page_size ->
        Enum.all?(config.jobs, &successful_job?(jobs, &1, id, config.workflow_sha))

      _ ->
        false
    end
  end

  defp successful_job?(jobs, {name, label}, id, sha) do
    case Enum.filter(jobs, &named?(&1, "name", name)) do
      [
        %{
          "status" => "completed",
          "conclusion" => "success",
          "labels" => [^label],
          "runner_id" => runner,
          "runner_group_id" => 0,
          "runner_name" => "GitHub Actions " <> runner_name,
          "run_id" => ^id,
          "head_sha" => ^sha
        }
      ] ->
        positive_integer?(runner) and runner_name != ""

      _ ->
        false
    end
  end

  defp finished(key, candidate, id, outcome) do
    {:finished,
     %{
       key: key,
       candidate: candidate,
       attempt: attempt_id(id),
       outcome: outcome,
       evidence: run_path(candidate, id) <> "/attempts/1"
     }}
  end

  defp positive_integer?(value), do: is_integer(value) and value > 0
  defp named?(item, field, expected), do: is_map(item) and item[field] == expected

  defp valid_jobs?(jobs), do: is_map(jobs) and map_size(jobs) > 0 and Enum.all?(jobs, &valid_job?/1)
  defp valid_job?({name, label}), do: is_binary(name) and name != "" and label in @labels
  defp valid_branch?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_\/-]*\z/, value)
  defp valid_sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
  defp valid_intent?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
  defp title(key, candidate), do: "Symphony #{key} #{candidate.head} #{candidate.base}"
  defp attempt_id(id), do: "#{id}/1"
  defp repo_path(candidate), do: "/repos/" <> candidate.repository
  defp workflow_path(candidate, config), do: repo_path(candidate) <> "/actions/workflows/#{config.workflow_id}"
  defp run_path(candidate, id), do: repo_path(candidate) <> "/actions/runs/#{id}"

  defp get(config, path) do
    case config.transport.request(:get, path, nil) do
      {:ok, 200, payload} -> {:ok, payload}
      _ -> :unknown
    end
  end

  defp post(config, path, body), do: config.transport.request(:post, path, body)
end
