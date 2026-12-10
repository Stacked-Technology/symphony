defmodule SymphonyElixir.TrustedAdapterCommand do
  @moduledoc """
  Run one explicitly registered operation on an operator-owned launcher.

  Protocol: one JSON object and LF on stdin; reply with one JSON object and
  exit zero. The launcher must not wait for EOF or emit diagnostics: output
  streams are merged. Malformed output, nonzero status, or timing ambiguity
  yields no usable result. Do not blindly
  retry writes after an unknown result. Payloads and responses are not logged.

  Deployment must enforce the guard against changes by workers to the
  launcher, its ancestors, interpreter, and dependencies. The subprocess
  receives a minimal environment, not the coordinator's credentials, but this
  is not a sandbox for untrusted executables.
  """

  import Bitwise, only: [band: 2]

  @type plan :: %{
          launcher: String.t(),
          owner_uid: non_neg_integer(),
          guard: (String.t() -> :ok | :error),
          operations: [String.t()],
          timeout_ms: pos_integer(),
          max_input_bytes: pos_integer(),
          max_output_bytes: pos_integer()
        }
  @type result :: {:ok, map()} | {:error, :invalid_adapter_request | :launcher_unverified} | {:hold, :unknown}
  @helper_env Enum.map(
                ~w(LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH DYLD_FRAMEWORK_PATH),
                &{String.to_charlist(&1), false}
              )
  @child_env ["-i", "HOME=/dev/null", "PATH=/usr/bin:/bin", "LC_ALL=C"]
  @avoided_launchers ["sh", "bash", "zsh", "dash", "fish", "ksh", "env", "git", "gh", "sudo"]

  @type refusal ::
          :launcher_missing
          | :launcher_not_regular
          | :launcher_wrong_owner
          | :launcher_unsafe_mode
          | :launcher_guard_rejected
          | :launcher_check_failed
  @type diagnostic_result :: result() | {:error, {:launcher_unverified, refusal()}}

  defguard is_launcher_refusal(reason)
           when reason in [
                  :launcher_missing,
                  :launcher_not_regular,
                  :launcher_wrong_owner,
                  :launcher_unsafe_mode,
                  :launcher_guard_rejected,
                  :launcher_check_failed
                ]

  @spec run(plan(), String.t(), map()) :: result()
  def run(plan, operation, payload) do
    case run_diagnostic(plan, operation, payload) do
      {:error, {:launcher_unverified, _reason}} -> {:error, :launcher_unverified}
      result -> result
    end
  end

  @doc "Return a safe launcher refusal reason without exposing paths or subprocess output."
  @spec run_diagnostic(plan(), String.t(), map()) :: diagnostic_result()
  def run_diagnostic(plan, operation, payload) when is_map(payload) do
    with true <- valid_plan?(plan),
         true <- operation in plan.operations,
         {:ok, json} <- Jason.encode(payload),
         true <- byte_size(json) + 1 <= plan.max_input_bytes do
      execute_isolated(plan, operation, json <> "\n")
    else
      _ -> {:error, :invalid_adapter_request}
    end
  end

  def run_diagnostic(_, _, _), do: {:error, :invalid_adapter_request}

  defp valid_plan?(%{
         launcher: launcher,
         owner_uid: uid,
         guard: guard,
         operations: operations,
         timeout_ms: timeout,
         max_input_bytes: input,
         max_output_bytes: output
       }) do
    path?(launcher) and valid_operations?(operations) and is_integer(uid) and uid >= 0 and is_function(guard, 1) and
      is_integer(timeout) and timeout in 1..120_000 and limit?(input) and limit?(output)
  end

  defp valid_plan?(_), do: false

  defp valid_operations?(operations) when is_list(operations) do
    operations != [] and Enum.uniq(operations) == operations and Enum.all?(operations, &operation?/1)
  end

  defp valid_operations?(_), do: false

  defp operation?(operation) do
    is_binary(operation) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, operation)
  end

  defp path?(path) do
    is_binary(path) and byte_size(path) in 1..4096 and String.valid?(path) and not String.contains?(path, <<0>>) and
      Path.type(path) == :absolute and Path.expand(path) == path and Path.basename(path) not in @avoided_launchers
  end

  defp limit?(value), do: is_integer(value) and value in 1..1_048_576

  defp execute_isolated(plan, operation, input) do
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          case verify_launcher(plan) do
            :ok -> invoke(plan, operation, input)
            {:error, reason} -> {:error, {:launcher_unverified, reason}}
          end

        exit({tag, result})
      end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {^tag, result}} -> result
      {:DOWN, ^monitor, :process, ^pid, _} -> {:hold, :unknown}
    after
      plan.timeout_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:hold, :unknown}
    end
  end

  defp verify_launcher(%{launcher: launcher, owner_uid: owner, guard: guard}) do
    case File.lstat(launcher) do
      {:ok, %File.Stat{type: type}} when type != :regular ->
        {:error, :launcher_not_regular}

      {:ok, %File.Stat{uid: uid}} when uid != owner ->
        {:error, :launcher_wrong_owner}

      {:ok, %File.Stat{mode: mode}} when band(mode, 0o022) != 0 or band(mode, 0o111) == 0 ->
        {:error, :launcher_unsafe_mode}

      {:ok, %File.Stat{}} ->
        if guard.(launcher) == :ok, do: :ok, else: {:error, :launcher_guard_rejected}

      {:error, :enoent} ->
        {:error, :launcher_missing}

      {:error, _} ->
        {:error, :launcher_check_failed}
    end
  end

  defp invoke(plan, operation, input) do
    port =
      Port.open({:spawn_executable, "/usr/bin/env"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        {:env, @helper_env},
        {:cd, "/"},
        {:args, @child_env ++ [plan.launcher, operation]}
      ])

    if :erlang.port_command(port, input, [:nosuspend]),
      do: collect(port, plan.max_output_bytes, [], 0),
      else: {:hold, :unknown}
  end

  defp collect(port, limit, chunks, size) do
    receive do
      {^port, {:data, data}} when byte_size(data) + size <= limit ->
        collect(port, limit, [data | chunks], size + byte_size(data))

      {^port, {:data, _}} ->
        {:hold, :unknown}

      {^port, {:exit_status, 0}} ->
        decode(chunks)

      {^port, {:exit_status, _}} ->
        {:hold, :unknown}
    end
  end

  defp decode(chunks) do
    case chunks |> Enum.reverse() |> IO.iodata_to_binary() |> Jason.decode() do
      {:ok, %{} = response} -> {:ok, response}
      _ -> {:hold, :unknown}
    end
  end
end
