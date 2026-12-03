defmodule SymphonyElixir.GitHub.OperatorCandidateGit do
  @moduledoc """
  Operator-only Git command adapter for creating an immutable candidate ref.

  The trusted runner must execute only the supplied argv with a pinned Git
  binary, one bounded deadline, bounded output, no prompts, and no shell.
  It must verify the configured checkout is operator-owned and cannot be
  modified by coding workers, and supply only the operator's approved user
  credential setup. The runner must not preserve worker-controlled Git or
  credential environment variables, config overrides, PATH, or hooks.

  The configured remote namespace must already have immutable server policy
  and require a separate verified create-only admission claim (for example,
  through CandidateRef). This adapter does not install that policy, copy
  credentials, update a target ref, or retry. After an uncertain response,
  the caller must reconcile by authenticated readback, not call create again.
  """

  alias SymphonyElixir.GitHub.BranchName

  @type settings :: %{
          repository: String.t(),
          target: String.t(),
          namespace: String.t(),
          checkout: String.t()
        }
  @type intent :: %{
          repository: String.t(),
          target: String.t(),
          base: String.t(),
          head: String.t(),
          tree: String.t(),
          ref: String.t()
        }
  @type runner :: (String.t(), [String.t()] -> {:ok, String.t()} | :error)
  @type result :: :accepted | :unknown | {:error, atom()}

  @doc "Send no more than one exact, absent-ref-lease push to github.com."
  @spec create(settings(), intent(), runner()) :: result()
  def create(
        %{repository: repo, target: target, namespace: namespace, checkout: checkout},
        %{repository: repo, target: target, base: base, head: head, tree: tree, ref: ref},
        run
      )
      when is_function(run, 2) do
    if valid_checkout?(checkout) and repository?(repo) and valid_scope?(target, namespace, ref, head) and
         Enum.all?([base, head, tree], &oid?/1) and base != head do
      verify_and_push(run, checkout, "https://github.com/#{repo}.git", ref, head, tree)
    else
      {:error, :invalid_candidate_git_scope}
    end
  end

  def create(_, _, _), do: {:error, :invalid_candidate_git_scope}

  defp verify_and_push(run, checkout, remote, ref, head, tree) do
    with {:ok, config} <- run.(checkout, ["config", "--show-scope", "--name-only", "--null", "--list"]),
         true <- safe_config?(config),
         :ok <- exact_object(run, checkout, head <> "^{commit}", head),
         :ok <- exact_object(run, checkout, head <> "^{tree}", tree) do
      case run.(checkout, push_args(remote, ref, head)) do
        {:ok, accepted} when is_binary(accepted) -> :accepted
        _ -> :unknown
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :git_config_unverified}
    end
  end

  defp exact_object(run, checkout, expression, exact) do
    case run.(checkout, ["rev-parse", "--verify", "--end-of-options", expression]) do
      {:ok, output} when is_binary(output) ->
        if String.trim(output) == exact, do: :ok, else: {:error, :candidate_object_unverified}

      _ ->
        {:error, :candidate_object_unverified}
    end
  end

  defp push_args(remote, ref, head) do
    [
      "-c",
      "core.hooksPath=/dev/null",
      "-c",
      "protocol.allow=never",
      "-c",
      "protocol.https.allow=always",
      "-c",
      "http.followRedirects=false",
      "-c",
      "http.sslVerify=true",
      "-c",
      "push.followTags=false",
      "push",
      "--no-verify",
      "--no-signed",
      "--no-follow-tags",
      "--recurse-submodules=no",
      "--force-with-lease=#{ref}:",
      "--",
      remote,
      "#{head}:#{ref}"
    ]
  end

  defp safe_config?(""), do: true

  defp safe_config?(config) when is_binary(config) and byte_size(config) <= 65_536 do
    # Do not read values: they can contain credentials. A NUL-terminated
    # scope/key pair is the documented output of Git's name-only listing.
    case config |> :binary.split(<<0>>, [:global]) |> Enum.reverse() do
      ["" | entries] ->
        entries
        |> Enum.reverse()
        |> Enum.chunk_every(2)
        |> Enum.all?(&safe_entry?/1)

      _ ->
        false
    end
  end

  defp safe_config?(_), do: false

  defp safe_entry?([scope, key]) when scope in ["system", "global", "local", "worktree"] do
    if String.valid?(key) and key != "" do
      key = String.downcase(key)
      no_url_rewrite = not String.starts_with?(key, ["url.", "remote.https://", "remote.http://"])

      no_local_override =
        scope in ["system", "global"] or
          not String.starts_with?(key, ["credential.", "http.", "include", "core.askpass", "protocol."])

      no_transport_override =
        key != "push.pushoption" and
          not (String.starts_with?(key, "http.") and String.ends_with?(key, [".followredirects", ".sslverify"]))

      no_url_rewrite and no_local_override and no_transport_override
    else
      false
    end
  end

  defp safe_entry?(_), do: false

  defp valid_checkout?(path) when is_binary(path) do
    String.valid?(path) and Path.type(path) == :absolute and Path.expand(path) == path and
      not String.contains?(path, <<0>>)
  end

  defp valid_checkout?(_), do: false

  defp repository?(repo) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo)
  end

  defp valid_scope?(target, namespace, ref, head) do
    BranchName.valid?(target) and BranchName.valid?(namespace) and oid?(head) and
      ref == "refs/heads/#{namespace}/#{head}" and target != namespace and
      not String.starts_with?(target, namespace <> "/") and not String.starts_with?(namespace, target <> "/")
  end

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
