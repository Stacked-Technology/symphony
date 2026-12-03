defmodule SymphonyElixir.LocalValidationWorker do
  @moduledoc """
  Execute a named operator-approved command against one isolated candidate.

  The caller must supply a trusted, isolated checkout (including its parent
  path, Git metadata and linked worktree), protected from other workers, and
  an independent snapshot probe verifying HEAD, tree and tracked cleanliness.
  Configure only audited standalone tools and exact argv, not shells,
  executable worktree content, or commands which load repository scripts or
  plugins. The subprocess receives no inherited credentials. If the tool
  can open arbitrary paths or network connections, the operator must supply
  a sandbox at the host boundary; this module does not install one.

  Timeout, too much output, or checkout drift are uncertain outcomes: no
  evidence can be used for release, and the caller must reconcile an
  outstanding worker lease rather than rerun automatically.
  """

  import Bitwise, only: [band: 2]

  @type candidate :: %{head: String.t(), tree: String.t()}
  @type snapshot :: %{head: String.t(), tree: String.t(), tracked_clean: boolean()}
  @type command :: {String.t(), [String.t()]}
  @type plan :: %{
          checkout: String.t(),
          owner_uid: non_neg_integer(),
          commands: %{optional(String.t()) => command()},
          snapshot: (String.t() -> {:ok, snapshot()} | :error),
          timeout_ms: pos_integer(),
          log_bytes: pos_integer()
        }
  @type evidence :: %{
          exit_code: non_neg_integer(),
          output_bytes: non_neg_integer(),
          output_sha256: String.t(),
          candidate: candidate(),
          command_id: String.t()
        }
  @type result :: {:ok, evidence()} | {:failed, evidence()} | {:hold, atom()} | {:error, atom()}

  @launcher_env Enum.map(
                  ~w(LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH DYLD_FRAMEWORK_PATH),
                  &{String.to_charlist(&1), false}
                )
  @env ["-i", "HOME=/dev/null", "PATH=/usr/bin:/bin", "LC_ALL=C", "GIT_TERMINAL_PROMPT=0"]

  @spec run(plan(), candidate(), String.t()) :: result()
  def run(
        %{
          checkout: checkout,
          owner_uid: uid,
          commands: commands,
          snapshot: snapshot,
          timeout_ms: timeout,
          log_bytes: limit
        },
        %{head: head, tree: tree},
        command_id
      )
      when is_integer(uid) and uid >= 0 and is_map(commands) and is_function(snapshot, 1) and is_integer(timeout) and
             timeout in 1..900_000 and is_integer(limit) and limit in 1..1_048_576 do
    with true <- trusted_candidate?(checkout, uid, head, tree, command_id),
         {exe, args} <- Map.get(commands, command_id),
         true <- safe_executable?(exe, checkout, uid) and arguments?(args) do
      candidate = %{head: head, tree: tree}
      execute_isolated(checkout, uid, candidate, snapshot, {command_id, exe, args}, timeout, limit)
    else
      _ -> {:error, :unverified_launch_plan}
    end
  end

  def run(_, _, _), do: {:error, :unverified_launch_plan}

  defp execute_isolated(checkout, uid, candidate, snapshot, command, timeout, limit) do
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result = validate(checkout, uid, candidate, snapshot, command, limit)
        exit({tag, result})
      end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {^tag, result}} -> result
      {:DOWN, ^monitor, :process, ^pid, _} -> {:hold, :execution_unknown}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:hold, :deadline}
    end
  end

  defp validate(checkout, uid, candidate, snapshot, {command_id, exe, args}, limit) do
    with true <- exact?(snapshot, checkout, candidate),
         {:ok, code, bytes, hash} <- execute(checkout, exe, args, limit),
         true <- safe_directory?(checkout, uid) and exact?(snapshot, checkout, candidate) do
      evidence = %{
        candidate: candidate,
        command_id: command_id,
        exit_code: code,
        output_bytes: bytes,
        output_sha256: Base.encode16(hash, case: :lower)
      }

      if code == 0, do: {:ok, evidence}, else: {:failed, evidence}
    else
      {:hold, _} = outcome -> outcome
      false -> {:hold, :checkout_unverified}
    end
  end

  defp trusted_candidate?(checkout, uid, head, tree, command_id) do
    safe_directory?(checkout, uid) and oid?(head) and oid?(tree) and literal?(command_id, 256)
  end

  defp exact?(snapshot, checkout, %{head: head, tree: tree}) do
    match?({:ok, %{head: ^head, tree: ^tree, tracked_clean: true}}, snapshot.(checkout))
  end

  defp execute(checkout, exe, args, limit) do
    port =
      Port.open({:spawn_executable, "/usr/bin/env"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        {:env, @launcher_env},
        {:cd, checkout},
        {:args, @env ++ [exe | args]}
      ])

    collect(port, 0, :crypto.hash_init(:sha256), limit)
  end

  defp collect(port, count, hash, limit) do
    receive do
      {^port, {:data, chunk}} when count + byte_size(chunk) <= limit ->
        collect(port, count + byte_size(chunk), :crypto.hash_update(hash, chunk), limit)

      {^port, {:data, _}} ->
        {:hold, :output_limit}

      {^port, {:exit_status, code}} when code in 126..127 ->
        # env(1) uses these codes when it cannot launch the command.
        {:hold, :execution_unknown}

      {^port, {:exit_status, code}} ->
        {:ok, code, count, :crypto.hash_final(hash)}
    end
  end

  defp safe_directory?(path, uid) do
    with true <- absolute?(path),
         {:ok, %File.Stat{type: :directory, uid: ^uid, mode: mode}} <- File.lstat(path) do
      band(mode, 0o022) == 0
    else
      _ -> false
    end
  end

  defp safe_executable?(exe, checkout, uid) do
    with true <- absolute?(exe) and not String.starts_with?(exe, checkout <> "/"),
         true <- Path.basename(exe) not in ["env", "sh", "bash", "zsh", "dash", "fish", "ksh"],
         {:ok, %File.Stat{type: :regular, uid: owner, mode: mode}} <- File.lstat(exe) do
      owner in [0, uid] and band(mode, 0o022) == 0 and band(mode, 0o111) != 0
    else
      _ -> false
    end
  end

  defp arguments?(args) do
    is_list(args) and length(args) <= 128 and Enum.all?(args, &literal?(&1, 8192))
  end

  defp absolute?(value), do: literal?(value, 4096) and Path.type(value) == :absolute and Path.expand(value) == value

  defp literal?(value, max) do
    is_binary(value) and byte_size(value) in 1..max and String.valid?(value) and not String.contains?(value, <<0>>)
  end

  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
end
