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
        "GIT_TERMINAL_PROMPT" => "0",
        "GIT_ALLOW_PROTOCOL" => ""
      })
      |> Map.merge(environment)

    options = ["-C", repository, "-c", "core.hooksPath=/dev/null", "-c", "merge.renormalize=false"]
    System.cmd("git", options ++ args, env: clean, stderr_to_stdout: true)
  rescue
    ErlangError -> {"", 128}
  end

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
