defmodule SymphonyElixir.GitHub.CheckedMerge do
  @moduledoc """
  Opt-in integration merge through the trusted operator's authenticated GitHub API.

  Call only from the single release owner after admission and review. The
  caller supplies an operator-verified receipt and a repository-bound transport.
  Do not supply worker-generated evidence or give the transport to coding agents.
  """

  alias SymphonyElixir.GitHub.BranchName

  @type transport :: (:get | :put, String.t(), map() | nil -> {:ok, map() | list()} | {:error, term()})
  @type result :: {:ok, String.t()} | {:error, atom()}

  @doc """
  Squash a checked, single-parent candidate by default. Set `:mode` to
  `:merge` to keep its original ancestry, and supply a transport scoped to the
  exact base-to-head compare. Both modes require server-enforced current-base
  checks because the merge API pins only the head. For a ruleset-only
  branch, explicitly pin the application ID for each required context using
  `:required_check_integrations`; its keys include the primary required check.

  Merge mode verifies the exact ordered parents and tree again after the
  write. Strict checks do not pin the target to a particular SHA: if the target
  advances to another ancestor of the checked head during the request, refuse
  to confirm a merge against that different parent. After a lost response,
  reconcile by reading the PR, never by retrying the write.
  """
  @spec run(term(), term(), transport()) :: result()
  def run(%{repository: repository, target: target, required_check: required_check} = settings, receipt, request)
      when is_binary(repository) and is_binary(required_check) and required_check != "" and is_function(request, 3) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/, repository) and BranchName.valid?(target),
         %{repository: ^repository, target: ^target, number: number, base: base, head: head, tree: tree} <- receipt,
         %{outcome: :passed, reviewed: true}
         when is_integer(number) and number > 0 <- receipt,
         true <- Enum.all?([base, head, tree], &sha?/1) and base != head,
         mode when mode in [:squash, :merge] <- Map.get(settings, :mode, :squash) do
      scope = "/repos/#{repository}"
      pr_path = "#{scope}/pulls/#{number}"
      branch_path = "#{scope}/branches/" <> URI.encode(target, &URI.char_unreserved?/1)
      paths = {scope, pr_path, branch_path}
      identity = %{repo: repository, target: target, number: number, base: base, head: head, tree: tree, mode: mode}
      check_and_merge(request, paths, identity, required_check, Map.get(settings, :required_check_integrations, %{}))
    else
      _ -> {:error, :invalid_merge_scope_or_receipt}
    end
  end

  def run(_settings, _receipt, _request), do: {:error, :invalid_merge_scope_or_receipt}

  defp check_and_merge(request, {scope, pr_path, _branch_path} = paths, identity, required_check, integrations) do
    base = identity.base

    case read_pr(request, pr_path, identity) do
      {:ok, %{"state" => "closed", "merged" => true, "merge_commit_sha" => commit}} ->
        confirm_commit(request, scope, identity, commit)

      {:ok, %{"state" => "open", "draft" => false, "base" => %{"sha" => ^base}}} ->
        merge_open(request, paths, identity, required_check, integrations)

      _ ->
        {:error, :stale_or_unverified_candidate}
    end
  end

  defp read_pr(request, pr_path, %{repo: repo, target: target, number: number, head: head}) do
    with {:ok, %{"number" => ^number, "base" => pr_base, "head" => pr_head} = pr} <- request.(:get, pr_path, nil),
         %{"ref" => ^target, "repo" => %{"full_name" => ^repo}} <- pr_base,
         %{"sha" => ^head, "repo" => %{"full_name" => ^repo}} <- pr_head do
      {:ok, pr}
    else
      _ -> {:error, :unverified_pr}
    end
  end

  defp merge_open(request, {scope, pr_path, branch_path}, %{target: target, base: base, head: head} = identity, required_check, integrations) do
    with :ok <- verify_candidate(request, scope, identity),
         :ok <- verify_protection(request, scope, branch_path, target, required_check, integrations),
         {:ok, %{"name" => ^target, "commit" => %{"sha" => ^base}}} <- request.(:get, branch_path, nil) do
      body = %{"sha" => head, "merge_method" => Atom.to_string(identity.mode)}
      result = request.(:put, "#{pr_path}/merge", body)
      verify_outcome(result, request, pr_path, scope, identity)
    else
      {:error, :strict_protection_required} = error -> error
      _ -> {:error, :stale_or_unverified_candidate}
    end
  end

  defp verify_candidate(request, scope, %{head: head, tree: tree} = identity) do
    with {:ok, %{"sha" => ^head, "parents" => parents, "tree" => %{"sha" => ^tree}}} <-
           request.(:get, "#{scope}/git/commits/#{head}", nil),
         true <- accepted_ancestry?(request, scope, identity, parents) do
      :ok
    end
  end

  defp accepted_ancestry?(_request, _scope, %{base: base, mode: :squash}, parents),
    do: match?([%{"sha" => ^base}], parents)

  defp accepted_ancestry?(request, scope, %{base: base, head: head, mode: :merge}, parents)
       when is_list(parents) and parents != [] do
    response = request.(:get, "#{scope}/compare/#{base}...#{head}?per_page=1", nil)

    match?(
      {:ok,
       %{
         "status" => "ahead",
         "ahead_by" => ahead,
         "behind_by" => 0,
         "base_commit" => %{"sha" => ^base},
         "merge_base_commit" => %{"sha" => ^base}
       }}
      when is_integer(ahead) and ahead > 0,
      response
    )
  end

  defp accepted_ancestry?(_request, _scope, _identity, _parents), do: false

  defp verify_protection(request, scope, branch_path, target, required_check, integrations) do
    with true <- valid_integrations?(integrations),
         {:ok,
          %{
            "enforce_admins" => %{"enabled" => true},
            "allow_force_pushes" => %{"enabled" => false},
            "allow_deletions" => %{"enabled" => false},
            "required_status_checks" => direct
          }} <- request.(:get, "#{branch_path}/protection", nil),
         true <- strict_checks?(request, scope, target, direct, required_check, integrations) do
      :ok
    else
      _ -> {:error, :strict_protection_required}
    end
  end

  defp valid_integrations?(checks) when is_map(checks) and map_size(checks) <= 32,
    do: Enum.all?(checks, fn {name, id} -> is_binary(name) and name != "" and is_integer(id) and id > 0 end)

  defp valid_integrations?(_), do: false

  defp strict_checks?(_, _, _, %{"strict" => true, "checks" => checks}, required, integrations),
    do: checks_match?(checks, "app_id", required, integrations)

  defp strict_checks?(request, scope, target, nil, required, integrations) do
    path = scope <> "/rules/branches/" <> URI.encode(target, &URI.char_unreserved?/1)

    # This endpoint returns only rules active for the pinned branch. Do not
    # infer strictness from check results, a policy name, or any other branch.
    with true <- Map.has_key?(integrations, required),
         {:ok,
          [
            %{
              "type" => "required_status_checks",
              "parameters" => %{
                "strict_required_status_checks_policy" => true,
                "do_not_enforce_on_create" => false,
                "required_status_checks" => checks
              }
            }
          ]} <- request.(:get, path, nil) do
      checks_match?(checks, "integration_id", required, integrations)
    else
      _ -> false
    end
  end

  defp strict_checks?(_, _, _, _, _, _), do: false

  defp checks_match?(checks, key, required, integrations) when is_list(checks) and length(checks) <= 100 do
    requirements = Map.put_new(integrations, required, :any_bound_app)

    Enum.all?(requirements, fn {name, expected} ->
      case Enum.filter(checks, &match?(%{"context" => ^name}, &1)) do
        [%{^key => id}] when is_integer(id) and id > 0 -> expected == :any_bound_app or id == expected
        _ -> false
      end
    end)
  end

  defp checks_match?(_, _, _, _), do: false

  defp verify_outcome(result, request, pr_path, scope, identity) do
    with {:ok, %{"state" => "closed", "merged" => true, "merge_commit_sha" => commit}} <-
           read_pr(request, pr_path, identity),
         {:ok, ^commit} <- confirm_commit(request, scope, identity, commit) do
      {:ok, commit}
    else
      _ ->
        case result do
          {:ok, %{"merged" => false}} -> {:error, :merge_refused}
          _ -> {:error, :merge_unconfirmed}
        end
    end
  end

  defp confirm_commit(request, scope, %{tree: tree, base: base} = identity, commit) do
    with true <- sha?(commit) and commit != base,
         {:ok, %{"sha" => ^commit, "parents" => parents, "tree" => %{"sha" => ^tree}}} <-
           request.(:get, "#{scope}/git/commits/#{commit}", nil),
         true <- expected_parents?(identity, parents) do
      {:ok, commit}
    else
      _ -> {:error, :merge_unconfirmed}
    end
  end

  defp expected_parents?(%{mode: :squash, base: base}, parents), do: match?([%{"sha" => ^base}], parents)

  defp expected_parents?(%{mode: :merge, base: base, head: head}, parents),
    do: match?([%{"sha" => ^base}, %{"sha" => ^head}], parents)

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
