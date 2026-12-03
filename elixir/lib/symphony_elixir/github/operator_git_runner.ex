defmodule SymphonyElixir.GitHub.OperatorGitRunner do
  @moduledoc """
  Bounded, noninteractive executor for OperatorCandidateGit's narrow argv contract.

  Settings must be supplied by the operator. The checkout and Git configuration
  must be inaccessible for writes by coding workers; this is a deployment
  precondition, not an Elixir sandbox. The absolute Git executable, PATH and
  global config (including any credential helpers/includes) must be trusted.
  """

  @config ["config", "--show-scope", "--name-only", "--null", "--list"]
  @object ["rev-parse", "--verify", "--end-of-options"]
  @push [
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
    "--recurse-submodules=no"
  ]
  @launcher_env Enum.map(
                  ~w(LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH DYLD_FRAMEWORK_PATH),
                  &{String.to_charlist(&1), false}
                )
  @output_limit 65_536
  @max_timeout 60_000

  @type settings :: %{
          git: String.t(),
          checkout: String.t(),
          home: String.t(),
          config: String.t(),
          path: [String.t()],
          repository: String.t(),
          target: String.t(),
          namespace: String.t(),
          timeout_ms: pos_integer()
        }
  @type runner :: (String.t(), [String.t()] -> {:ok, binary()} | :error)

  @doc "Build the operator callback. Errors disclose neither raw output nor environment."
  @spec new(settings()) :: {:ok, runner()} | :error
  def new(%{git: git, checkout: checkout, home: home, config: config, path: path, timeout_ms: timeout} = settings)
      when is_list(path) and is_integer(timeout) and timeout > 0 and timeout <= @max_timeout do
    if path != [] and Enum.all?([git, checkout, home, config | path], &path?/1) and
         Enum.all?(path, &(not String.contains?(&1, ":"))) and scope?(settings) do
      {:ok,
       fn
         ^checkout, argv -> execute_if_allowed(settings, argv)
         _, _ -> :error
       end}
    else
      :error
    end
  end

  def new(_), do: :error

  defp execute_if_allowed(settings, argv) do
    case allow(settings, argv) do
      {:ok, kind, exact} -> execute_isolated(settings, kind, exact)
      :error -> :error
    end
  end

  defp allow(_settings, @config), do: {:ok, :config, @config}

  defp allow(_settings, @object ++ [expression] = argv) do
    if is_binary(expression) and Regex.match?(~r/\A[0-9a-f]{40}\^\{(?:commit|tree)\}\z/, expression),
      do: {:ok, :object, argv},
      else: :error
  end

  defp allow(settings, @push ++ [lease, "--", remote, refspec]) when is_binary(refspec) do
    with true <- remote == "https://github.com/#{settings.repository}.git",
         [head, ref] <- String.split(refspec, ":"),
         true <- Regex.match?(~r/\A[0-9a-f]{40}\z/, head),
         true <- ref == "refs/heads/#{settings.namespace}/#{head}",
         true <- lease == "--force-with-lease=#{ref}:" do
      # Porcelain gives a single explicit new-ref status; all other output is uncertain.
      {:ok, {:push, remote, refspec}, @push ++ ["--porcelain", lease, "--", remote, refspec]}
    else
      _ -> :error
    end
  end

  defp allow(_, _), do: :error

  defp execute_isolated(settings, kind, argv) do
    tag = make_ref()
    {pid, monitor} = spawn_monitor(fn -> exit({tag, execute(settings, kind, argv)}) end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {^tag, {:ok, _} = ok}} -> ok
      {:DOWN, ^monitor, :process, ^pid, _} -> :error
    end
  end

  defp execute(settings, kind, argv) do
    deadline = System.monotonic_time(:millisecond) + settings.timeout_ms

    port =
      Port.open({:spawn_executable, "/usr/bin/env"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        {:cd, settings.checkout},
        {:env, @launcher_env},
        {:args, ["-i" | environment(settings)] ++ [settings.git | argv]}
      ])

    collect(port, kind, deadline, [])
  end

  defp environment(settings) do
    [
      "HOME=#{settings.home}",
      "PATH=#{Enum.join(settings.path, ":")}",
      "LC_ALL=C",
      "GIT_CONFIG_NOSYSTEM=1",
      "GIT_CONFIG_GLOBAL=#{settings.config}",
      "GIT_TERMINAL_PROMPT=0",
      "GIT_ASKPASS=/usr/bin/false",
      "GIT_NO_REPLACE_OBJECTS=1",
      "GIT_OPTIONAL_LOCKS=0"
    ]
  end

  defp collect(port, kind, deadline, chunks, size \\ 0) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} when byte_size(data) + size <= @output_limit ->
        collect(port, kind, deadline, [data | chunks], size + byte_size(data))

      {^port, {:data, _}} ->
        close(port)

      {^port, {:exit_status, 0}} ->
        if System.monotonic_time(:millisecond) <= deadline,
          do: accept(kind, IO.iodata_to_binary(Enum.reverse(chunks))),
          else: :error

      {^port, {:exit_status, _}} ->
        :error
    after
      wait -> close(port)
    end
  end

  defp close(port) do
    # The short-lived process owns the port and any late messages. Asynchronous
    # close is harmless even if the port has just exited.
    send(port, {self(), :close})
    :error
  end

  defp accept(:config, ""), do: {:ok, ""}

  defp accept(:config, data) do
    if Regex.match?(~r/\A(?:(?:system|global|local|worktree)\x00[^\x00\r\n]+\x00)+\z/, data),
      do: {:ok, data},
      else: :error
  end

  defp accept(:object, data) do
    if Regex.match?(~r/\A[0-9a-f]{40}\n\z/, data), do: {:ok, data}, else: :error
  end

  defp accept({:push, remote, refspec}, data) do
    case String.split(data, "\n") do
      ["To " <> ^remote, "*\t" <> status, "Done", ""] ->
        if status == refspec <> "\t[new branch]", do: {:ok, ""}, else: :error

      _ ->
        :error
    end
  end

  defp scope?(%{repository: repo, target: target, namespace: namespace}) do
    is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo) and
      branch?(target) and branch?(namespace) and target != namespace and
      not String.starts_with?(target, namespace <> "/") and not String.starts_with?(namespace, target <> "/")
  end

  defp scope?(_), do: false

  defp branch?(branch) do
    is_binary(branch) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_.\/-]*\z/, branch) and
      not String.contains?(branch, ["..", "//"]) and not String.ends_with?(branch, ["/", "."]) and
      Enum.all?(String.split(branch, "/"), &(not String.starts_with?(&1, ".") and not String.ends_with?(&1, ".lock")))
  end

  defp path?(path) do
    is_binary(path) and String.valid?(path) and Path.type(path) == :absolute and
      Path.expand(path) == path and not String.contains?(path, <<0>>)
  end
end
