defmodule SymphonyElixir.GitHub.CheckedMerge do
  @moduledoc """
  Opt-in integration merge through the trusted operator's authenticated GitHub API.

  Call only from the single release owner after admission and review. The
  caller supplies an operator-verified receipt and a repository-bound transport.
  Do not supply worker-generated evidence or give the transport to coding agents.
  """

  alias SymphonyElixir.GitHub.BranchName

  @type transport :: (:get | :put, String.t(), map() | nil -> {:ok, map()} | {:error, term()})
  @type result :: {:ok, String.t()} | {:error, atom()}

  @doc """
  Squash a checked, single-parent candidate into its configured target. Require
  server-enforced current-base checks because the merge API pins only the head.
  After a lost response reconcile by reading the PR, never by retrying the write.
  """
  @spec run(term(), term(), transport()) :: result()
  def run(%{repository: repository, target: target, required_check: required_check}, receipt, request)
      when is_binary(repository) and is_binary(required_check) and required_check != "" and is_function(request, 3) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/, repository) and BranchName.valid?(target),
         %{repository: ^repository, target: ^target, number: number, base: base, head: head, tree: tree} <- receipt,
         %{outcome: :passed, reviewed: true}
         when is_integer(number) and number > 0 <- receipt,
         true <- Enum.all?([base, head, tree], &sha?/1) and base != head do
      scope = "/repos/#{repository}"
      pr_path = "#{scope}/pulls/#{number}"
      branch_path = "#{scope}/branches/" <> URI.encode(target, &URI.char_unreserved?/1)
      paths = {scope, pr_path, branch_path}
      identity = {repository, target, base, head, tree}
      check_and_merge(request, paths, identity, required_check)
    else
      _ -> {:error, :invalid_merge_scope_or_receipt}
    end
  end

  def run(_settings, _receipt, _request), do: {:error, :invalid_merge_scope_or_receipt}

  defp check_and_merge(request, {scope, pr_path, _branch_path} = paths, {repo, target, base, head, tree} = identity, required_check) do
    with {:ok, %{"base" => pr_base, "head" => pr_head} = pr} <- request.(:get, pr_path, nil),
         %{"ref" => ^target, "repo" => %{"full_name" => ^repo}} <- pr_base,
         %{"sha" => ^head, "repo" => %{"full_name" => ^repo}} <- pr_head do
      case pr do
        %{"state" => "closed", "merged" => true, "merge_commit_sha" => commit} ->
          confirm_commit(request, scope, base, tree, commit)

        %{"state" => "open", "draft" => false, "base" => %{"sha" => ^base}} ->
          merge_open(request, paths, identity, required_check)

        _ ->
          {:error, :stale_or_unverified_candidate}
      end
    else
      _ -> {:error, :stale_or_unverified_candidate}
    end
  end

  defp merge_open(request, {scope, pr_path, branch_path}, {_repo, target, base, head, tree}, required_check) do
    with {:ok, %{"sha" => ^head, "parents" => [%{"sha" => ^base}], "tree" => %{"sha" => ^tree}}} <-
           request.(:get, "#{scope}/git/commits/#{head}", nil),
         :ok <- verify_protection(request, branch_path, required_check),
         {:ok, %{"name" => ^target, "commit" => %{"sha" => ^base}}} <- request.(:get, branch_path, nil) do
      result = request.(:put, "#{pr_path}/merge", %{"sha" => head, "merge_method" => "squash"})
      verify_outcome(result, request, pr_path, scope, base, tree)
    else
      {:error, :strict_protection_required} = error -> error
      _ -> {:error, :stale_or_unverified_candidate}
    end
  end

  defp verify_protection(request, branch_path, required_check) do
    with {:ok,
          %{
            "enforce_admins" => %{"enabled" => true},
            "allow_force_pushes" => %{"enabled" => false},
            "allow_deletions" => %{"enabled" => false},
            "required_status_checks" => %{"strict" => true, "checks" => checks}
          }}
         when is_list(checks) <- request.(:get, "#{branch_path}/protection", nil),
         true <- Enum.any?(checks, &match?(%{"context" => ^required_check, "app_id" => id} when is_integer(id) and id > 0, &1)) do
      :ok
    else
      _ -> {:error, :strict_protection_required}
    end
  end

  defp verify_outcome(result, request, pr_path, scope, base, tree) do
    with {:ok, %{"merged" => true, "merge_commit_sha" => commit}} <- request.(:get, pr_path, nil),
         {:ok, ^commit} <- confirm_commit(request, scope, base, tree, commit) do
      {:ok, commit}
    else
      _ ->
        case result do
          {:ok, %{"merged" => false}} -> {:error, :merge_refused}
          _ -> {:error, :merge_unconfirmed}
        end
    end
  end

  defp confirm_commit(request, scope, base, tree, commit) do
    with true <- sha?(commit),
         {:ok, %{"sha" => ^commit, "parents" => [%{"sha" => ^base}], "tree" => %{"sha" => ^tree}}} <-
           request.(:get, "#{scope}/git/commits/#{commit}", nil) do
      {:ok, commit}
    else
      _ -> {:error, :merge_unconfirmed}
    end
  end

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
