defmodule SymphonyElixir.BatchCandidate do
  @moduledoc """
  Prepare a Git candidate without updating refs, touching the worktree, or
  publishing. Each ordered changeset is integrated with a merge commit whose
  second parent is its original commit, preserving attribution and history.

  Use an operator-owned local checkout with no untrusted local Git settings
  or external merge drivers. All required objects must already be present;
  this module does not fetch, push, sign commits, or accept untrusted checkout
  paths. The caller must independently verify admission/CI evidence and
  protect or retain the returned candidate before publication.
  """

  @type identity :: %{name: String.t(), email: String.t(), timestamp: non_neg_integer()}
  @type candidate :: %{base: String.t(), head: String.t(), tree: String.t(), changesets: [String.t()]}
  @type failure ::
          :invalid_candidate_request | :missing_or_unbased_changeset | :git_unavailable | {:conflict, String.t()}

  @type rebased :: %{
          candidate: candidate() | nil,
          rebased: [%{original: String.t(), commit: String.t()}],
          conflicts: [String.t()],
          already_integrated: [String.t()],
          unchanged: [String.t()],
          blocked: [%{original: String.t(), prerequisites: [String.t()]}],
          interactions: [%{original: String.t(), with: [String.t()]}]
        }
  @type rebase_failure ::
          :invalid_candidate_request
          | :unverified_original_candidate
          | :unverified_new_base
          | :target_not_descendant
          | :git_unavailable

  @doc """
  Rebuild an exact previously assembled candidate after the target advances.
  Each retained replacement is an independent merge onto the exact new base
  whose second parent is the original worker commit. Reconsolidation of those
  replacements yields the returned candidate. No refs, index, or worktree are
  updated. The caller must durably requeue the original task identities with
  their corresponding replacement commits and validate the new candidate.

  Return direct conflicts separately from interactions with another retained
  changeset. A changeset containing another still-pending original changeset
  is blocked rather than replaying its prerequisite under a different task.
  `already_integrated` reports only original commit ancestry, not task
  completion or absence of reverts. `unchanged` reports an equal merged tree,
  not a publication receipt. Neither group is automatically replayed.
  """
  @spec rebase(String.t(), candidate(), String.t(), identity()) :: {:ok, rebased()} | {:error, rebase_failure()}
  def rebase(repository, %{base: base, head: head, tree: tree, changesets: changesets}, new_base, identity)
      when length(changesets) in 1..32 do
    with true <- valid_rebase_request?(repository, base, head, tree, changesets, new_base, identity),
         :ok <- local_git_only(repository),
         :ok <- verify_original(repository, base, head, tree, changesets),
         {:ok, new_tree} <- new_target(repository, base, new_base),
         {:ok, already} <- ancestral_changes(repository, new_base, changesets) do
      reconsolidate(repository, new_base, new_tree, changesets, already, identity)
    else
      false -> {:error, :invalid_candidate_request}
      {:error, _} = error -> error
    end
  end

  def rebase(_, _, _, _), do: {:error, :invalid_candidate_request}

  @doc """
  Build one candidate from the exact base and ordered full commit IDs. Each
  changeset must descend from the supplied base. A conflict returns no
  candidate or changed ref; Git may have written unreferenced objects.
  """
  @spec prepare(String.t(), String.t(), [String.t()], identity()) :: {:ok, candidate()} | {:error, failure()}
  def prepare(repository, base, [_ | _] = changesets, identity) when is_integer(length(changesets)) do
    with true <- valid_request?(repository, base, changesets, identity),
         :ok <- local_git_only(repository),
         true <- exact_commit?(repository, base),
         true <- Enum.all?(changesets, &based_change?(repository, base, &1)) do
      case integrate(repository, base, changesets, identity) do
        {:ok, head, tree} -> {:ok, %{base: base, head: head, tree: tree, changesets: changesets}}
        {:error, _} = error -> error
      end
    else
      false -> {:error, :missing_or_unbased_changeset}
      :invalid -> {:error, :invalid_candidate_request}
      {:error, :git_unavailable} = error -> error
    end
  end

  def prepare(_, _, _, _), do: {:error, :invalid_candidate_request}

  defp valid_rebase_request?(repository, base, head, tree, changesets, new_base, identity) do
    new_base != base and head != base and Enum.all?([head, tree, new_base], &oid?/1) and
      valid_request?(repository, base, changesets, identity) == true
  end

  defp verify_original(repository, base, head, tree, changesets) do
    verified =
      exact_commit?(repository, base) and
        Enum.all?(changesets, &based_change?(repository, base, &1)) and
        commit_tree(repository, head) == {:ok, tree} and
        lineage?(repository, head, Enum.reverse(changesets), base)

    if verified, do: :ok, else: {:error, :unverified_original_candidate}
  end

  defp lineage?(_repository, base, [], base), do: true
  defp lineage?(_repository, _other, [], _base), do: false

  defp lineage?(repository, head, [original | rest], base) do
    with {output, 0} <- git(repository, ["rev-list", "--parents", "-n", "1", head]),
         [^head, previous, ^original] <- String.split(output),
         true <- oid?(previous) do
      lineage?(repository, previous, rest, base)
    else
      _ -> false
    end
  end

  defp new_target(repository, original_base, new_base) do
    case commit_tree(repository, new_base) do
      {:ok, tree} ->
        case ancestor(repository, original_base, new_base) do
          :ancestor -> {:ok, tree}
          :unrelated -> {:error, :target_not_descendant}
          {:error, _} = error -> error
        end

      :error ->
        {:error, :unverified_new_base}
    end
  end

  defp commit_tree(repository, commit) do
    with true <- exact_commit?(repository, commit),
         {output, 0} <- git(repository, ["rev-parse", commit <> "^{tree}"]),
         tree = String.trim(output),
         true <- oid?(tree) and git(repository, ["cat-file", "-t", tree]) == {"tree
", 0} do
      {:ok, tree}
    else
      _ -> :error
    end
  end

  defp ancestor(repository, base, head) do
    case git(repository, ["merge-base", "--is-ancestor", base, head]) do
      {_, 0} -> :ancestor
      {_, 1} -> :unrelated
      _ -> {:error, :git_unavailable}
    end
  end

  defp ancestral_changes(repository, head, changesets) do
    result =
      Enum.reduce_while(changesets, [], fn original, matched ->
        case ancestor(repository, original, head) do
          :ancestor -> {:cont, [original | matched]}
          :unrelated -> {:cont, matched}
          {:error, _} = error -> {:halt, error}
        end
      end)

    case result do
      {:error, _} = error -> error
      originals -> {:ok, Enum.reverse(originals)}
    end
  end

  defp reconsolidate(repository, base, tree, originals, already, identity) do
    pending = originals -- already

    initial = %{
      head: base,
      tree: tree,
      rebased: [],
      conflicts: [],
      unchanged: [],
      blocked: [],
      interactions: []
    }

    policy = %{repository: repository, base: base, tree: tree, pending: pending, identity: identity}

    result =
      Enum.reduce_while(pending, initial, fn original, state ->
        case rebase_change(policy, original, state) do
          {:error, _} = error -> {:halt, error}
          next -> {:cont, next}
        end
      end)

    rebase_result(result, base, already)
  end

  defp rebase_change(policy, original, state) do
    case pending_prerequisites(policy, original) do
      {:ok, []} -> replay_change(policy, original, state)
      {:ok, prereqs} -> %{state | blocked: [%{original: original, prerequisites: prereqs} | state.blocked]}
      {:error, _} = error -> error
    end
  end

  defp pending_prerequisites(%{repository: repo, base: base, pending: pending}, original) do
    with {output, 0} <- git(repo, ["rev-list", "--max-count=4097", original, "^" <> base, "--"]),
         [_ | _] = commits <- String.split(output),
         true <- length(commits) <= 4096 and Enum.all?(commits, &oid?/1) do
      ancestry = MapSet.new(commits)
      {:ok, Enum.filter(pending, &(&1 != original and MapSet.member?(ancestry, &1)))}
    else
      _ -> {:error, :git_unavailable}
    end
  end

  defp replay_change(%{repository: repo, base: base, tree: base_tree, identity: identity} = policy, original, state) do
    case step(repo, base, original, identity) do
      {:ok, _, ^base_tree} -> %{state | unchanged: [original | state.unchanged]}
      {:ok, commit, _} -> consolidate_change(policy, %{original: original, commit: commit}, state)
      {:error, {:conflict, ^original}} -> %{state | conflicts: [original | state.conflicts]}
      {:error, _} = error -> error
    end
  end

  defp consolidate_change(%{repository: repo, identity: identity}, pair, state) do
    case step(repo, state.head, pair.commit, identity) do
      {:ok, head, tree} ->
        %{state | head: head, tree: tree, rebased: [pair | state.rebased]}

      {:error, {:conflict, _}} ->
        prefix = Enum.map(Enum.reverse(state.rebased), & &1.original)
        %{state | interactions: [%{original: pair.original, with: prefix} | state.interactions]}

      {:error, _} = error ->
        error
    end
  end

  defp rebase_result({:error, _} = error, _base, _already), do: error

  defp rebase_result(state, base, already) do
    rebased = Enum.reverse(state.rebased)
    candidate = reassembled_candidate(state, base, rebased)

    {:ok,
     %{
       candidate: candidate,
       rebased: rebased,
       already_integrated: already,
       conflicts: Enum.reverse(state.conflicts),
       unchanged: Enum.reverse(state.unchanged),
       blocked: Enum.reverse(state.blocked),
       interactions: Enum.reverse(state.interactions)
     }}
  end

  defp reassembled_candidate(_state, _base, []), do: nil

  defp reassembled_candidate(state, base, rebased),
    do: %{base: base, head: state.head, tree: state.tree, changesets: Enum.map(rebased, & &1.commit)}

  defp valid_request?(repository, base, changesets, identity) do
    if is_binary(repository) and Path.type(repository) == :absolute and oid?(base) and
         Enum.all?(changesets, &oid?/1) and Enum.uniq(changesets) == changesets and valid_identity?(identity) do
      true
    else
      :invalid
    end
  end

  defp valid_identity?(%{name: name, email: email, timestamp: timestamp}) do
    valid_field?(name) and valid_field?(email) and String.contains?(email, "@") and
      is_integer(timestamp) and timestamp >= 0
  end

  defp valid_identity?(_), do: false

  defp valid_field?(value) do
    is_binary(value) and byte_size(value) in 1..254 and String.valid?(value) and
      not Regex.match?(~r/[<>\x00-\x1f\x7f]/u, value)
  end

  defp local_git_only(repository) do
    # Reject custom merge drivers rather than execute incidental local config.
    case git(repository, ["config", "--name-only", "--get-regexp", ~S(^merge\..+\.driver$)]) do
      {"", 1} -> :ok
      _ -> {:error, :git_unavailable}
    end
  end

  defp exact_commit?(repository, oid), do: git(repository, ["cat-file", "-t", oid]) == {"commit\n", 0}

  defp based_change?(repository, base, head) do
    head != base and exact_commit?(repository, head) and
      match?({_, 0}, git(repository, ["merge-base", "--is-ancestor", base, head]))
  end

  defp integrate(repository, base, changesets, identity) do
    Enum.reduce_while(changesets, {:ok, base, nil}, fn change, {:ok, previous, _tree} ->
      case step(repository, previous, change, identity) do
        {:ok, _, _} = candidate -> {:cont, candidate}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp step(repository, previous, change, identity) do
    case git(repository, ["merge-tree", "--write-tree", previous, change]) do
      {output, 0} -> write_commit(repository, previous, change, String.trim(output), identity)
      {_, 1} -> {:error, {:conflict, change}}
      _ -> {:error, :git_unavailable}
    end
  end

  defp write_commit(repository, previous, change, tree, identity) do
    with true <- oid?(tree),
         {output, 0} <-
           git(
             repository,
             ["commit-tree", tree, "-p", previous, "-p", change, "--no-gpg-sign", "-m", "Integrate changeset #{change}"],
             commit_environment(identity)
           ),
         oid = String.trim(output),
         true <- oid?(oid) do
      {:ok, oid, tree}
    else
      _ -> {:error, :git_unavailable}
    end
  end

  defp commit_environment(%{name: name, email: email, timestamp: timestamp}) do
    date = "@#{timestamp} +0000"

    %{
      "GIT_AUTHOR_NAME" => name,
      "GIT_AUTHOR_EMAIL" => email,
      "GIT_AUTHOR_DATE" => date,
      "GIT_COMMITTER_NAME" => name,
      "GIT_COMMITTER_EMAIL" => email,
      "GIT_COMMITTER_DATE" => date
    }
  end

  defp git(repository, args, environment \\ %{}) do
    clean =
      System.get_env()
      |> Map.new(fn {key, _} -> {key, nil} end)
      |> Map.merge(%{
        "LC_ALL" => "C",
        "PATH" => "/usr/bin:/bin",
        "GIT_CONFIG_NOSYSTEM" => "1",
        "GIT_CONFIG_GLOBAL" => "/dev/null",
        "GIT_NO_LAZY_FETCH" => "1",
        "GIT_NO_REPLACE_OBJECTS" => "1",
        "GIT_GRAFT_FILE" => "/dev/null",
        "GIT_TERMINAL_PROMPT" => "0",
        "GIT_ALLOW_PROTOCOL" => ""
      })
      |> Map.merge(environment)

    options = ["-C", repository, "-c", "core.hooksPath=/dev/null", "-c", "merge.renormalize=false"]
    options = options ++ ["-c", "advice.graftFileDeprecated=false"]
    System.cmd("git", options ++ args, env: clean, stderr_to_stdout: true)
  rescue
    ErlangError -> {"", 128}
  end

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
