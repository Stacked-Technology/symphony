defmodule SymphonyElixir.BatchDelivery do
  @moduledoc """
  Opt-in trusted coordinator entry point for validating and proposing one Git batch.

  This first slice accepts independent, single-commit changesets based on the same
  target revision. It does not change the ordinary worker, tracker, or PR lifecycle.
  A caller supplies trusted validation and publication adapters. The latter receives
  the exact expected base as a precondition and must enforce it at publication;
  the local check alone cannot close a remote concurrent-update race.
  """

  @type request :: %{
          repository: String.t(),
          target_ref: String.t(),
          base: String.t(),
          changesets: [String.t()]
        }
  @type candidate :: %{
          repository: String.t(),
          target_ref: String.t(),
          base: String.t(),
          changesets: [String.t()],
          sha: String.t()
        }
  @type validator :: (String.t(), String.t() -> :ok | {:error, term()})
  @type publisher :: (candidate() -> {:ok, term()} | {:error, term()})

  @doc """
  Run a batch for an explicitly selected workflow delivery mode.

  Pass `settings.delivery.mode` from the validated workflow. The caller supplies
  the Git changesets and both trusted adapters for either opt-in mode.
  """
  @spec run(:traditional_pr | :batch_pr | :local_first, request(), validator(), publisher()) ::
          {:ok, term()} | {:error, term()}
  def run(:traditional_pr, _request, _validate, _publish), do: {:error, :batch_delivery_disabled}

  def run(mode, request, validate, publish) when mode in [:batch_pr, :local_first] do
    run(request, validate, publish)
  end

  @doc """
  Validate the exact combined candidate in a fresh detached checkout, and submit
  at most one proposal to the trusted publisher. Never merges the target ref.
  """
  @spec run(request(), validator(), publisher()) :: {:ok, term()} | {:error, term()}
  def run(%{repository: repo, target_ref: ref, base: base, changesets: changesets}, validate, publish) do
    with :ok <- validate_request(repo, ref, base, changesets),
         :ok <- check_base(repo, ref, base),
         :ok <- check_changesets(repo, base, changesets),
         {:ok, sha} <- combine(repo, base, changesets),
         :ok <- validate_candidate(repo, sha, validate),
         :ok <- check_base(repo, ref, base) do
      publish.(%{repository: repo, target_ref: ref, base: base, changesets: changesets, sha: sha})
    end
  end

  defp validate_request(repo, ref, base, changesets) do
    if Path.type(repo) == :absolute and String.starts_with?(ref, "refs/heads/") and
         match?({:ok, _}, git(repo, ["check-ref-format", ref])) and
         match?([_, _ | _], changesets) and Enum.uniq(changesets) == changesets and
         valid_sha?(base) and Enum.all?(changesets, &valid_sha?/1) do
      :ok
    else
      {:error, :invalid_request}
    end
  end

  defp valid_sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/, value)

  defp check_base(repo, ref, base) do
    case git(repo, ["show-ref", "--verify", "--hash", ref]) do
      {:ok, ^base} -> :ok
      _ -> {:error, :stale_base}
    end
  end

  defp check_changesets(repo, base, changesets) do
    if Enum.all?(changesets, fn sha ->
         git(repo, ["rev-list", "--parents", "-n", "1", sha]) == {:ok, sha <> " " <> base}
       end) do
      :ok
    else
      {:error, :changesets_must_be_direct_children_of_base}
    end
  end

  defp combine(repo, base, changesets) do
    Enum.reduce_while(changesets, {:ok, base}, fn change, {:ok, parent} ->
      case merge(repo, parent, change) do
        {:ok, _sha} = success -> {:cont, success}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp merge(repo, parent, change) do
    case git(repo, ["merge-tree", "--write-tree", "--no-messages", parent, change]) do
      {:ok, tree} ->
        git(repo, [
          "-c",
          "user.name=Symphony Batch",
          "-c",
          "user.email=symphony@users.noreply.github.com",
          "commit-tree",
          tree,
          "-p",
          parent,
          "-p",
          change,
          "-m",
          "Integrate " <> change
        ])

      {:error, {:git_failed, status}} ->
        {:error, if(status == 1, do: :conflict, else: {:git_failed, status})}
    end
  end

  defp validate_candidate(repo, sha, validate) do
    checkout = Path.join(System.tmp_dir!(), "symphony-batch-" <> Base.url_encode64(:crypto.strong_rand_bytes(18)))

    with :ok <- File.mkdir(checkout) do
      try do
        with :ok <- File.chmod(checkout, 0o700),
             {:ok, object_format} <- git(repo, ["rev-parse", "--show-object-format"]),
             {:ok, _} <- git(checkout, ["init", "--object-format=" <> object_format]),
             {:ok, _} <- git(checkout, ["fetch", "--no-tags", "--", repo, sha]),
             {:ok, _} <- git(checkout, ["checkout", "--detach", sha]),
             :ok <- check_checkout(checkout, sha),
             :ok <- validate.(checkout, sha) do
          check_checkout(checkout, sha)
        end
      after
        File.rm_rf(checkout)
      end
    end
  end

  defp check_checkout(checkout, sha) do
    with {:ok, ^sha} <- git(checkout, ["rev-parse", "HEAD"]),
         {:ok, ""} <- git(checkout, ["status", "--porcelain=v1", "--untracked-files=no"]) do
      :ok
    else
      _ -> {:error, :candidate_changed}
    end
  end

  defp git(repo, args) do
    case System.cmd("git", ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false" | args],
           cd: repo,
           stderr_to_stdout: true,
           env: [
             {"GIT_DIR", nil},
             {"GIT_WORK_TREE", nil},
             {"GIT_COMMON_DIR", nil},
             {"GIT_INDEX_FILE", nil},
             {"GIT_OBJECT_DIRECTORY", nil},
             {"GIT_ALTERNATE_OBJECT_DIRECTORIES", nil},
             {"GIT_NO_REPLACE_OBJECTS", "1"},
             {"GIT_TERMINAL_PROMPT", "0"}
           ]
         ) do
      {output, 0} -> {:ok, String.trim(output)}
      {_output, status} -> {:error, {:git_failed, status}}
    end
  end
end
