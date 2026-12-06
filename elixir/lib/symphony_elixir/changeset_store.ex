defmodule SymphonyElixir.ChangesetStore do
  @moduledoc """
  Internal durable intake for a trusted local bare Git repository.

  The caller supplies a stable repository identity and imports the exact commit
  objects into the bare repository before recording them. The store pins those
  objects through internal refs. Keep the object database self-contained and the
  `refs/symphony/delivery/` namespace out of publication and ref pruning.

  Keys are versioned hashes of repository, target, head and base, plus the
  caller's stable worker submission identity for changesets. The same candidate
  key always names the same tree and ordered changeset keys. Recording it again
  preserves any hold. A hold keeps the first recorded uncertainty and the
  original candidate available for recovery.

  Each write publishes metadata and object retention together with a Git ref
  compare-and-set. If a caller loses the reply, it can retry the same request.
  Recovery reads the committed refs with no process state or remote access.
  The caller owns qualification, validation, and any action after recovery.
  """

  alias SymphonyElixir.GitHub.BranchName

  @commit_read_limit 65_536
  @commit_read_timeout_ms 500
  @enforce_keys [:git_dir, :repository]
  defstruct [:git_dir, :repository]

  @opaque t :: %__MODULE__{git_dir: Path.t(), repository: String.t()}
  @type key :: String.t()
  @type submission :: %{target: String.t(), head: String.t(), base: String.t(), worker: String.t()}
  @type candidate_input :: %{target: String.t(), head: String.t(), base: String.t(), changesets: [key()]}
  @type changeset :: %{
          key: key(),
          repository: String.t(),
          target: String.t(),
          head: String.t(),
          base: String.t(),
          worker: String.t()
        }
  @type candidate :: %{
          key: key(),
          repository: String.t(),
          target: String.t(),
          head: String.t(),
          base: String.t(),
          tree: String.t(),
          changesets: [key()],
          status: :recorded | {:held, String.t()}
        }
  @typep failure :: {:error, atom() | {:git_failed, non_neg_integer()}}

  @spec open(Path.t(), String.t()) :: {:ok, t()} | failure()
  def open(git_dir, repository) do
    with true <- identity?(git_dir) and Path.type(git_dir) == :absolute and identity?(repository),
         store = %__MODULE__{git_dir: git_dir, repository: repository},
         {:ok, "true"} <- git(store, ["rev-parse", "--is-bare-repository"]) do
      {:ok, store}
    else
      _ -> {:error, :invalid_store}
    end
  end

  @doc "Check the exact local mirror target, refusing symbolic refs and prefix matches."
  @spec verify_target(t(), map(), String.t()) :: :ok | {:error, :target_unverified}
  def verify_target(%__MODULE__{repository: repository} = store, %{repository: repository, target: target}, base) do
    if BranchName.valid?(target) and oid?(base) do
      ref = "refs/heads/" <> target

      with {:ok, output} <-
             git(store, ["for-each-ref", "--count=2", "--format=%(refname) %(objectname) %(symref)", ref]),
           [^ref, ^base] <- String.split(output),
           {:ok, _tree} <- exact_tree(store, base) do
        :ok
      else
        _ -> {:error, :target_unverified}
      end
    else
      {:error, :target_unverified}
    end
  end

  def verify_target(_, _, _), do: {:error, :target_unverified}

  @doc "Read the tree from a bounded local SHA-1 commit whose raw bytes hash to the exact requested head."
  @spec verified_commit_tree(t(), String.t(), String.t()) :: {:ok, String.t()} | :unknown
  def verified_commit_tree(%__MODULE__{repository: repository} = store, repository, head) do
    with <<_::binary-size(40)>> <- head,
         true <- oid?(head),
         git when is_binary(git) <- System.find_executable("git"),
         {:ok, <<"tree ", tree::binary-size(40), "\n", _::binary>> = raw} <- read_commit(git, store.git_dir, head),
         true <- oid?(tree),
         ^head <- Base.encode16(:crypto.hash(:sha, ["commit ", Integer.to_string(byte_size(raw)), <<0>>, raw]), case: :lower) do
      {:ok, tree}
    else
      _ -> :unknown
    end
  end

  def verified_commit_tree(_, _, _), do: :unknown

  @doc """
  Resolve admitted worker attempt identities against retained submissions in this exact scope.
  An absent attempt has not finished intake; two submissions for one active attempt are ambiguous.
  """
  @spec submitted_workers(t(), map(), String.t(), MapSet.t(String.t())) ::
          {:ok, %{optional(String.t()) => key()}} | {:error, :changeset_unverified}
  def submitted_workers(%__MODULE__{repository: repo} = store, %{repository: repo, target: target}, base, %MapSet{} = workers)
      when is_binary(target) do
    ref = "refs/heads/" <> target

    case recover_kind(store, :changesets) do
      {:ok, records} -> Enum.reduce_while(records, {:ok, %{}}, &match_submission(&1, &2, {ref, base, workers}))
      _ -> {:error, :changeset_unverified}
    end
  end

  def submitted_workers(_, _, _, _), do: {:error, :changeset_unverified}

  defp match_submission({key, %{target: ref, base: base, worker: worker}}, {:ok, matches}, {ref, base, workers}) do
    if MapSet.member?(workers, worker), do: unique_submission(matches, worker, key), else: {:cont, {:ok, matches}}
  end

  defp match_submission(_, acc, _), do: {:cont, acc}

  defp unique_submission(matches, worker, key) do
    if Map.has_key?(matches, worker),
      do: {:halt, {:error, :changeset_unverified}},
      else: {:cont, {:ok, Map.put(matches, worker, key)}}
  end

  @doc "Return exact retained commit paths, including both names of renamed files, after checking scope."
  @spec inventoried_changeset(t(), key(), map(), String.t()) ::
          {:ok, changeset(), [String.t()]} | {:error, :changeset_unverified}
  def inventoried_changeset(store, key, %{repository: repository, target: target}, base) do
    with {:ok, %{repository: ^repository, target: ref, base: ^base, head: head} = record} <-
           fetch_changeset(store, key),
         true <- ref == "refs/heads/" <> target,
         {:ok, _} <- checked_tree(store, record),
         {:ok, output} <- git(store, ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-only", "-z", base, head, "--"]),
         {:ok, paths} <- parse_paths(output) do
      {:ok, record, paths}
    else
      _ -> {:error, :changeset_unverified}
    end
  end

  defp parse_paths(output) do
    with ["" | reversed] <- Enum.reverse(:binary.split(output, <<0>>, [:global])),
         true <- length(reversed) <= 2048 and Enum.all?(reversed, &inventory_path?/1) do
      {:ok, Enum.reverse(reversed)}
    else
      _ -> {:error, :invalid_paths}
    end
  end

  defp inventory_path?(path) do
    byte_size(path) in 1..4096 and String.valid?(path) and
      not String.contains?(path, ["\\", "\r", "\n"]) and
      not Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."]))
  end

  @spec intake(t(), submission()) :: {:ok, key()} | failure()
  def intake(store, %{worker: worker} = input) when map_size(input) == 4 do
    with true <- revision?(input) and identity?(worker),
         {:ok, tree} <- checked_tree(store, input) do
      insert(store, :changesets, identify(store, :changesets, input), tree)
    else
      false -> {:error, :invalid_changeset}
      error -> error
    end
  end

  def intake(_store, _input), do: {:error, :invalid_changeset}

  @spec put_candidate(t(), candidate_input()) :: {:ok, key()} | failure()
  def put_candidate(store, %{changesets: keys} = input) when map_size(input) == 4 do
    with true <- revision?(input) and changeset_keys?(keys),
         {:ok, tree} <- checked_tree(store, input),
         :ok <- verify_members(store, input) do
      record = identify(store, :candidates, Map.merge(input, %{tree: tree, status: :recorded}))
      insert(store, :candidates, record, tree)
    else
      false -> {:error, :invalid_candidate}
      error -> error
    end
  end

  def put_candidate(_store, _input), do: {:error, :invalid_candidate}

  @spec fetch_changeset(t(), key()) :: {:ok, changeset()} | failure()
  def fetch_changeset(store, key), do: fetch(store, :changesets, key)

  @spec fetch_candidate(t(), key()) :: {:ok, candidate()} | failure()
  def fetch_candidate(store, key), do: fetch(store, :candidates, key)

  @spec hold_candidate(t(), key(), String.t()) :: :ok | failure()
  def hold_candidate(store, key, reason) do
    with true <- key?(key) and identity?(reason),
         {:ok, oid, record} <- read(store, :candidates, key) do
      hold(store, oid, record, reason)
    else
      false -> {:error, :invalid_hold}
      error -> error
    end
  end

  @doc """
  Recover both collections keyed by their durable identities. An unreadable
  record fails recovery so it cannot silently disappear from the caller's view.
  """
  @spec recover(t()) :: {:ok, %{changesets: %{key() => changeset()}, candidates: %{key() => candidate()}}} | failure()
  def recover(store) do
    # Candidates only refer to previously recorded changesets. Read them first
    # so a concurrently recorded candidate cannot outpace its members here.
    with {:ok, candidates} <- recover_kind(store, :candidates),
         {:ok, changesets} <- recover_kind(store, :changesets),
         :ok <- verify_recovered_members(candidates, changesets) do
      {:ok, %{changesets: changesets, candidates: candidates}}
    end
  end

  defp verify_recovered_members(candidates, changesets) do
    if Enum.all?(candidates, fn {_, candidate} -> recovered_members_match?(candidate, changesets) end) do
      :ok
    else
      {:error, :invalid_record}
    end
  end

  defp recovered_members_match?(candidate, changesets) do
    Enum.all?(candidate.changesets, fn key ->
      case changesets do
        %{^key => member} -> member.target == candidate.target and member.base == candidate.base
        _ -> false
      end
    end)
  end

  defp verify_members(store, %{changesets: keys, target: target, base: base, head: head}) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      result =
        case fetch_changeset(store, key) do
          {:ok, %{target: ^target, base: ^base, head: member}} -> ancestor(store, member, head)
          {:ok, _} -> {:error, :changeset_scope_mismatch}
          {:error, :not_found} -> {:error, :unknown_changeset}
          error -> error
        end

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp insert(store, kind, record, tree) do
    case read(store, kind, record.key) do
      {:error, :not_found} ->
        insert_new(store, kind, record, tree)

      existing ->
        match_existing(existing, record, {:error, :not_found})
    end
  end

  defp insert_new(store, kind, record, tree) do
    with {:ok, oid} <- write_record(store, record, tree, [record.head]) do
      case update_ref(store, kind, record.key, oid, "") do
        :ok -> {:ok, record.key}
        error -> match_existing(read(store, kind, record.key), record, error)
      end
    end
  end

  defp match_existing({:ok, _, saved}, record, _write_error) do
    if Map.delete(saved, :status) == Map.delete(record, :status), do: {:ok, record.key}, else: {:error, :record_conflict}
  end

  defp match_existing({:error, :not_found}, _record, write_error), do: write_error
  defp match_existing(error, _record, _write_error), do: error

  defp hold(_store, _oid, %{status: {:held, reason}}, reason), do: :ok
  defp hold(_store, _oid, %{status: {:held, _}}, _reason), do: {:error, :already_held}

  defp hold(store, previous, record, reason) do
    held = %{record | status: {:held, reason}}

    with {:ok, oid} <- write_record(store, held, record.tree, [record.head, previous]) do
      case update_ref(store, :candidates, record.key, oid, previous) do
        :ok ->
          :ok

        error ->
          reconcile_hold(fetch_candidate(store, record.key), reason, error)
      end
    end
  end

  defp reconcile_hold({:ok, %{status: {:held, reason}}}, reason, _error), do: :ok
  defp reconcile_hold({:ok, %{status: {:held, _}}}, _reason, _error), do: {:error, :already_held}
  defp reconcile_hold({:error, :invalid_record} = invalid, _reason, _error), do: invalid
  defp reconcile_hold(_readback, _reason, error), do: error

  defp fetch(store, kind, key) do
    with true <- key?(key),
         {:ok, _oid, record} <- read(store, kind, key) do
      {:ok, record}
    else
      false -> {:error, :invalid_key}
      error -> error
    end
  end

  defp read(store, kind, key) do
    with {:ok, refs} <- refs(store, kind, key) do
      case refs do
        [] -> {:error, :not_found}
        [{^key, oid}] -> decode_record(store, kind, key, oid)
        _ -> {:error, :invalid_record}
      end
    end
  end

  defp recover_kind(store, kind) do
    with {:ok, refs} <- refs(store, kind, "") do
      Enum.reduce_while(refs, {:ok, %{}}, &recover_record(store, kind, &1, &2))
    end
  end

  defp recover_record(_store, _kind, {key, _oid}, {:ok, records}) when is_map_key(records, key),
    do: {:halt, {:error, :invalid_record}}

  defp recover_record(store, kind, {key, oid}, {:ok, records}) do
    case decode_record(store, kind, key, oid) do
      {:ok, ^oid, record} -> {:cont, {:ok, Map.put(records, key, record)}}
      error -> {:halt, error}
    end
  end

  defp refs(store, kind, key) do
    prefix = ref_prefix(store, kind)

    with {:ok, output} <- git(store, ["for-each-ref", "--format=%(refname) %(objectname) %(symref)", prefix <> key]) do
      Enum.reduce_while(String.split(output, "\n", trim: true), {:ok, []}, &parse_ref(prefix, &1, &2))
    end
  end

  defp parse_ref(prefix, line, {:ok, refs}) do
    with [ref, oid] <- String.split(line),
         <<^prefix::binary-size(byte_size(prefix)), saved_key::binary>> <- ref,
         true <- key?(saved_key) and oid?(oid) do
      {:cont, {:ok, [{saved_key, oid} | refs]}}
    else
      _ -> {:halt, {:error, :invalid_record}}
    end
  end

  defp decode_record(store, kind, key, oid) do
    with {:ok, output} <- git(store, ["show", "-s", "--no-notes", "--no-show-signature", "--format=%P%n%T%n%B", oid]),
         [parents, tree, encoded] <- String.split(output, "\n"),
         {:ok, binary} <- Base.decode64(encoded),
         {decoded, used} <- :erlang.binary_to_term(binary, [:safe, :used]),
         {1, %{key: ^key, repository: repository, head: head} = record} <- decoded,
         true <- used == byte_size(binary) and repository == store.repository,
         [^head | _] <- String.split(parents),
         true <- revision?(record) and valid_record?(kind, record, tree) and record_key(kind, record) == key do
      {:ok, oid, record}
    else
      _ -> {:error, :invalid_record}
    end
  rescue
    ArgumentError -> {:error, :invalid_record}
  end

  defp valid_record?(:changesets, %{worker: worker} = record, tree), do: map_size(record) == 6 and identity?(worker) and oid?(tree)

  defp valid_record?(:candidates, %{tree: tree, changesets: keys, status: status} = record, tree),
    do: map_size(record) == 8 and oid?(tree) and changeset_keys?(keys) and valid_status?(status)

  defp valid_record?(_kind, _record, _tree), do: false

  defp valid_status?(:recorded), do: true
  defp valid_status?({:held, reason}), do: identity?(reason)
  defp valid_status?(_status), do: false

  defp write_record(store, record, tree, parents) do
    message = Base.encode64(:erlang.term_to_binary({1, record}))
    parent_args = Enum.flat_map(parents, &["-p", &1])
    git(store, ["commit-tree", tree | parent_args] ++ ["-m", message])
  end

  defp update_ref(store, kind, key, oid, previous) do
    with {:ok, ""} <- git(store, ["update-ref", "--no-deref", ref_prefix(store, kind) <> key, oid, previous]), do: :ok
  end

  defp identify(store, kind, input) do
    record = Map.put(input, :repository, store.repository)
    Map.put(record, :key, record_key(kind, record))
  end

  defp record_key(kind, %{repository: repository, target: target, head: head, base: base} = record),
    do: digest({1, kind, repository, target, head, base, Map.get(record, :worker)})

  defp ref_prefix(store, kind), do: "refs/symphony/delivery/v1/#{digest(store.repository)}/#{kind}/"
  defp digest(term), do: :sha256 |> :crypto.hash(:erlang.term_to_binary(term)) |> Base.encode16(case: :lower)

  defp revision?(%{target: target, head: head, base: base}), do: identity?(target) and oid?(head) and oid?(base) and head != base
  defp revision?(_), do: false

  defp identity?(value), do: is_binary(value) and String.valid?(value) and String.trim(value) != "" and not String.contains?(value, [<<0>>, "\r", "\n"])
  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/, value)
  defp key?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
  defp changeset_keys?([_ | _] = keys), do: unique_keys?(keys, %{})
  defp changeset_keys?(_), do: false

  defp unique_keys?([], _seen), do: true

  defp unique_keys?([key | rest], seen) do
    key?(key) and not Map.has_key?(seen, key) and unique_keys?(rest, Map.put(seen, key, true))
  end

  defp unique_keys?(_, _seen), do: false

  defp checked_tree(store, %{base: base, head: head}) do
    with {:ok, tree} <- exact_tree(store, head),
         {:ok, _base_tree} <- exact_tree(store, base),
         :ok <- ancestor(store, base, head) do
      {:ok, tree}
    end
  end

  defp exact_tree(store, head) do
    with {:ok, output} <- git(store, ["show", "-s", "--no-notes", "--no-show-signature", "--format=%H%n%T", head <> "^{commit}"]),
         [^head, tree] <- String.split(output, "\n"),
         true <- oid?(tree) do
      {:ok, tree}
    else
      _ -> {:error, :unknown_commit}
    end
  end

  defp ancestor(store, ancestor, head) do
    case git(store, ["merge-base", "--is-ancestor", ancestor, head]) do
      {:ok, ""} -> :ok
      {:error, {:git_failed, 1}} -> {:error, :not_an_ancestor}
      error -> error
    end
  end

  defp read_commit(git, git_dir, head) do
    args = [
      "-i",
      "LC_ALL=C",
      "PATH=/usr/bin:/bin",
      "GIT_CONFIG_GLOBAL=/dev/null",
      "GIT_CONFIG_NOSYSTEM=1",
      "GIT_NO_LAZY_FETCH=1",
      "GIT_ALLOW_PROTOCOL=",
      git,
      "--git-dir",
      git_dir,
      "--no-replace-objects",
      "cat-file",
      "commit",
      head
    ]

    deadline = System.monotonic_time(:millisecond) + @commit_read_timeout_ms
    port = Port.open({:spawn_executable, "/usr/bin/env"}, [:binary, :exit_status, :stderr_to_stdout, cd: "/", args: args])

    try do
      collect_commit(port, deadline, 0, [])
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ -> :unknown
  end

  defp collect_commit(port, deadline, size, chunks) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} when remaining > 0 and size + byte_size(data) <= @commit_read_limit ->
        collect_commit(port, deadline, size + byte_size(data), [data | chunks])

      {^port, {:exit_status, 0}} ->
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        if System.monotonic_time(:millisecond) < deadline, do: {:ok, output}, else: :unknown

      {^port, _} ->
        :unknown
    after
      remaining -> :unknown
    end
  end

  defp git(store, args) do
    case System.cmd(
           "git",
           ["--git-dir", store.git_dir, "--no-replace-objects", "-c", "core.hooksPath=/dev/null", "-c", "core.fsync=all", "-c", "commit.gpgsign=false" | args],
           stderr_to_stdout: true,
           env: [
             {"GIT_CONFIG_GLOBAL", "/dev/null"},
             {"GIT_CONFIG_NOSYSTEM", "1"},
             {"GIT_CONFIG_COUNT", nil},
             {"GIT_CONFIG_PARAMETERS", nil},
             {"GIT_COMMON_DIR", nil},
             {"GIT_WORK_TREE", nil},
             {"GIT_OBJECT_DIRECTORY", nil},
             {"GIT_ALTERNATE_OBJECT_DIRECTORIES", nil},
             {"GIT_NAMESPACE", nil},
             {"GIT_NO_LAZY_FETCH", "1"},
             {"GIT_AUTHOR_NAME", "Symphony Delivery"},
             {"GIT_AUTHOR_EMAIL", "symphony@users.noreply.github.com"},
             {"GIT_AUTHOR_DATE", nil},
             {"GIT_COMMITTER_NAME", "Symphony Delivery"},
             {"GIT_COMMITTER_EMAIL", "symphony@users.noreply.github.com"},
             {"GIT_COMMITTER_DATE", nil}
           ]
         ) do
      {output, 0} -> {:ok, String.trim_trailing(output)}
      {_output, status} -> {:error, {:git_failed, status}}
    end
  end
end
