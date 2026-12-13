defmodule SymphonyElixir.OperatorGitRunnerTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.OperatorGitRunner

  @head String.duplicate("a", 40)
  @checkout "/tmp"
  @config ["config", "--show-scope", "--name-only", "--null", "--list"]
  @object ["rev-parse", "--verify", "--end-of-options", @head <> "^{commit}"]
  @remote "https://github.com/owner/test.git"
  @ref "refs/heads/candidates/" <> @head
  @specification @head <> ":" <> @ref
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
    "--recurse-submodules=no",
    "--force-with-lease=" <> @ref <> ":",
    "--",
    @remote,
    @specification
  ]

  setup do
    dir = Path.join(System.tmp_dir!(), "runner-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, script: Path.join(dir, "git-double")}
  end

  test "approves only the exact bound candidate creation shape", %{script: script} do
    run = runner(script, ~s(printf 'To #{@remote}\\n*\\t%s\\t[new branch]\\nDone\\n' "${22}"))
    assert run.(@checkout, @push) == {:ok, ""}
    assert run.("/not-configured", @push) == :error
    assert run.(@checkout, ["fetch", @remote]) == :error
    assert run.(@checkout, ["config", "--get", "credential.helper"]) == :error
    assert run.(@checkout, ["rev-parse", "--verify", "--end-of-options", "HEAD^{commit}"]) == :error
    assert run.(@checkout, List.replace_at(@push, -2, "https://example.com/owner/test.git")) == :error
    assert run.(@checkout, List.replace_at(@push, -1, "#{@head}:refs/heads/integration")) == :error
    assert run.(@checkout, List.replace_at(@push, -4, "--force-with-lease=#{@ref}:#{@head}")) == :error
  end

  test "validates permitted output and never returns a warning or raw push output", %{script: script} do
    assert runner(script, "printf '#{@head}\\n'").(@checkout, @object) == {:ok, @head <> "\n"}

    assert runner(script, "printf 'global\\000credential.helper\\000'").(@checkout, @config) ==
             {:ok, "global" <> <<0>> <> "credential.helper" <> <<0>>}

    assert runner(script, "true").(@checkout, @config) == {:ok, ""}
    assert runner(script, "printf 'secret' >&2").(@checkout, @config) == :error
    assert runner(script, "printf 'secret' >&2").(@checkout, @object) == :error
    assert runner(script, "exit 1").(@checkout, @push) == :error
    assert runner(script, "true").(@checkout, @push) == :error
  end

  test "replaces the inherited environment without reading tokens", %{script: script} do
    run =
      runner(script, """
      test "$HOME" = /tmp && test "$PATH" = /usr/bin:/bin && \
      test "$GIT_TERMINAL_PROMPT" = 0 && test "$GIT_CONFIG_GLOBAL" = /dev/null &&
      test -z "$USER" && printf '#{@head}\\n'
      """)

    assert run.(@checkout, @object) == {:ok, @head <> "\n"}
  end

  test "returns on short deadline and oversized output", %{script: script} do
    assert runner(script, "exec /bin/sleep 1", 10).(@checkout, @config) == :error
    assert runner(script, "/usr/bin/head -c 70000 /dev/zero").(@checkout, @config) == :error
  end

  test "fails closed on malformed settings" do
    assert OperatorGitRunner.new(%{}) == :error

    for changes <- [%{git: "git"}, %{namespace: "integration"}, %{path: ["bad"]}, %{timeout_ms: 0}] do
      assert OperatorGitRunner.new(Map.merge(settings("/usr/bin/git", 100), changes)) == :error
    end
  end

  test "fails closed when the checkout is gone", %{script: script} do
    missing = Path.join(Path.dirname(script), "missing")
    {:ok, run} = OperatorGitRunner.new(%{settings("/usr/bin/git", 1_000) | checkout: missing})
    assert run.(missing, @config) == :error
  end

  test "requires explicit scope" do
    assert OperatorGitRunner.new(Map.delete(settings("/usr/bin/git", 1_000), :repository)) == :error
  end

  defp runner(script, body, timeout \\ 2_000) do
    # A timed-out process may still hold its executable open on Linux.
    script = "#{script}-#{System.unique_integer([:positive])}"
    File.write!(script, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(script, 0o700)
    {:ok, run} = OperatorGitRunner.new(settings(script, timeout))
    run
  end

  defp settings(git, timeout) do
    %{
      git: git,
      checkout: @checkout,
      home: "/tmp",
      config: "/dev/null",
      path: ["/usr/bin", "/bin"],
      repository: "owner/test",
      target: "integration",
      namespace: "candidates",
      timeout_ms: timeout
    }
  end
end
