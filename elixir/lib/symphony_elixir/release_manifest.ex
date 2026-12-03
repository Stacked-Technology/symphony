defmodule SymphonyElixir.ReleaseManifest do
  @moduledoc """
  Content-addressed release records and a read-only artifact promotion gate.

  Building a manifest establishes only identity, not trust. The trusted release
  owner records a manifest only after verifying validation and artifact
  provenance for the exact source. The lookup supplied to promotion must read
  only such owner-attested, eligible releases. A coding worker must never be
  able to populate that lookup or attest its own validation. The caller must
  fetch the artifact by digest and check its bytes before deployment; this
  module does not build, download, tag or deploy anything.
  """

  @type digest :: String.t()
  @type task :: %{id: String.t(), commits: [String.t()]}
  @type scope :: %{repository: String.t(), target: String.t()}
  @type manifest :: %{
          id: digest(),
          repository: String.t(),
          target: String.t(),
          source: %{commit: String.t(), tree: String.t()},
          tasks: [task()],
          validations: [String.t()],
          artifacts: %{String.t() => digest()},
          previous: digest() | nil
        }
  @type lookup_key :: digest() | {:current, String.t(), String.t()}
  @type lookup :: (lookup_key() -> {:ok, manifest() | digest()} | :error)
  @type operation :: :promote | :rollback
  @type artifact :: %{manifest_id: digest(), source: map(), component: String.t(), digest: digest()}

  @doc """
  Validate and hash a release record. Reordering task records, commits within
  a task, validation references, and artifact entries does not alter identity.
  """
  @spec build(map()) :: {:ok, manifest()} | {:error, :invalid_manifest}
  def build(%{
        repository: repository,
        target: target,
        source: %{commit: commit, tree: tree},
        tasks: tasks,
        validations: validations,
        artifacts: artifacts,
        previous: previous
      }) do
    with true <- valid_repository?(repository) and valid_target?(target) and git_hash?(commit) and git_hash?(tree),
         {:ok, tasks} <- normalize_tasks(tasks),
         true <- valid_validations?(validations) and valid_artifacts?(artifacts),
         true <- is_nil(previous) or digest?(previous) do
      identity =
        {:release_manifest_v1, repository, target, commit, tree, Enum.map(tasks, &{&1.id, &1.commits}), Enum.sort(validations), Enum.sort(artifacts), previous}

      id = identity |> :erlang.term_to_binary([:deterministic]) |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

      {:ok,
       %{
         id: id,
         repository: repository,
         target: target,
         source: %{commit: commit, tree: tree},
         tasks: tasks,
         validations: Enum.sort(validations),
         artifacts: artifacts,
         previous: previous
       }}
    else
      _ -> {:error, :invalid_manifest}
    end
  end

  def build(_), do: {:error, :invalid_manifest}

  @doc """
  Authorize an exact component digest from a trusted release. Rollback is
  limited to the currently deployed release's recorded previous known-good
  release. For rollback, `lookup.({:current, repository, target})` must return
  the authoritative deployed manifest ID, not a caller-supplied release ID.
  """
  @spec authorize(scope(), operation(), digest(), String.t(), digest(), lookup()) ::
          {:ok, artifact()} | {:error, :unverified_release_or_artifact}
  def authorize(%{repository: repository, target: target}, operation, id, component, digest, lookup)
      when is_function(lookup, 1) do
    with true <- token?(component) and digest?(digest),
         {:ok, release} <- trusted_release(lookup, repository, target, id),
         :ok <- qualify_operation(operation, lookup, release),
         {:ok, ^digest} <- Map.fetch(release.artifacts, component) do
      {:ok, %{manifest_id: id, source: release.source, component: component, digest: digest}}
    else
      _ -> {:error, :unverified_release_or_artifact}
    end
  end

  def authorize(_, _, _, _, _, _), do: {:error, :unverified_release_or_artifact}

  defp trusted_release(lookup, repository, target, id) do
    with true <- digest?(id),
         {:ok, %{id: ^id} = record} <- lookup.(id),
         {:ok, %{id: ^id, repository: ^repository, target: ^target} = normalized} <- build(record) do
      {:ok, normalized}
    else
      _ -> :error
    end
  end

  defp qualify_operation(:promote, _lookup, _release), do: :ok

  defp qualify_operation(:rollback, lookup, release) do
    with {:ok, current_id} when current_id != release.id <- lookup.({:current, release.repository, release.target}),
         {:ok, %{previous: prior}} when prior == release.id <-
           trusted_release(lookup, release.repository, release.target, current_id) do
      :ok
    else
      _ -> :error
    end
  end

  defp qualify_operation(_operation, _lookup, _release), do: :error

  defp valid_repository?(value) do
    is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.-]*\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)
  end

  defp valid_target?(value) do
    is_binary(value) and byte_size(value) in 1..255 and String.valid?(value) and
      not Regex.match?(~r/[\s\x00-\x1f\x7f]/u, value)
  end

  defp normalize_tasks([_ | _] = tasks) when is_integer(length(tasks)) do
    with true <- Enum.all?(tasks, &valid_task?/1),
         true <- Enum.uniq_by(tasks, & &1.id) == tasks do
      {:ok, tasks |> Enum.map(&%{id: &1.id, commits: Enum.sort(&1.commits)}) |> Enum.sort_by(& &1.id)}
    else
      _ -> :error
    end
  end

  defp normalize_tasks(_), do: :error

  defp valid_task?(%{id: id, commits: [_ | _] = commits}) when is_integer(length(commits)) do
    token?(id) and Enum.all?(commits, &git_hash?/1) and Enum.uniq(commits) == commits
  end

  defp valid_task?(_), do: false

  defp valid_validations?([_ | _] = values) when is_integer(length(values)) do
    Enum.all?(values, &token?/1) and Enum.uniq(values) == values
  end

  defp valid_validations?(_), do: false

  defp valid_artifacts?(artifacts) when is_map(artifacts) and map_size(artifacts) > 0 do
    Enum.all?(artifacts, fn {component, sha} -> token?(component) and digest?(sha) end)
  end

  defp valid_artifacts?(_), do: false

  defp token?(value) do
    is_binary(value) and byte_size(value) in 1..160 and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, value)
  end

  defp git_hash?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
end
