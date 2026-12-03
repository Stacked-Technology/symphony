defmodule SymphonyElixir.GitHub.OperatorCandidateGitTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.OperatorCandidateGit

  @repo "example/project"
  @target "release/v1.2"
  @namespace "delivery/candidates"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @ref "refs/heads/#{@namespace}/#{@head}"
  @checkout "/operator/checkout"
  @settings %{repository: @repo, target: @target, namespace: @namespace, checkout: @checkout}
  @intent %{repository: @repo, target: @target, base: @base, head: @head, tree: @tree, ref: @ref}
  @config ["global", "credential.helper", "local", "remote.origin.url", "local", "core.filemode", ""]

  test "uses one checked create with a lease requiring the exact destination ref to be absent" do
    assert :accepted = OperatorCandidateGit.create(@settings, @intent, runner(config: Enum.join(@config, <<0>>)))
    assert_receive {:git, @checkout, ["config", "--show-scope", "--name-only", "--null", "--list"]}
    assert_receive {:git, @checkout, ["rev-parse", "--verify", "--end-of-options", @head <> "^{commit}"]}
    assert_receive {:git, @checkout, ["rev-parse", "--verify", "--end-of-options", @head <> "^{tree}"]}
    assert_receive {:write, @checkout, args}

    assert args ==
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
               "--force-with-lease=#{@ref}:",
               "--",
               "https://github.com/#{@repo}.git",
               "#{@head}:#{@ref}"
             ]

    refute_received {:write, _, _}
  end

  test "a failed or ambiguous push is never repeated and requires readback by the owner" do
    assert :unknown = OperatorCandidateGit.create(@settings, @intent, runner(push: :error))
    assert_receive {:write, @checkout, _}
    refute_received {:write, _, _}
  end

  test "bad commit and tree evidence fail closed before the write" do
    for opts <- [[head: @base], [head: :error], [tree: @base], [tree: :error]] do
      assert {:error, :candidate_object_unverified} = OperatorCandidateGit.create(@settings, @intent, runner(opts))
    end

    refute_received {:write, _, _}
  end

  test "rejects rewriting URLs, local credential overrides and malformed config readback" do
    for config <- [
          ["global", "url.https://other.example/.insteadOf", ""],
          ["worktree", "credential.https://github.com.helper", ""],
          ["local", "http.extraheader", ""],
          ["global", "http.https://github.com.sslverify", ""],
          ["global", "http.https://github.com.followredirects", ""],
          ["global", "push.pushoption", ""],
          ["local", "include.path", ""],
          ["local", "core.askpass", ""],
          ["global", "remote.https://github.com/example/project.git.pushurl", ""],
          ["command", "push.followTags", ""],
          ["global", "", ""],
          ["global", "extra"],
          ["global", ""]
        ] do
      assert {:error, :git_config_unverified} =
               OperatorCandidateGit.create(@settings, @intent, runner(config: Enum.join(config, <<0>>)))
    end

    assert {:error, :git_config_unverified} = OperatorCandidateGit.create(@settings, @intent, runner(config: :error))
    assert {:error, :git_config_unverified} = OperatorCandidateGit.create(@settings, @intent, runner(config: 0))
    refute_received {:write, _, _}
  end

  test "rejects scope escapes, invalid ref syntax and non-exact heads before invoking runner" do
    for {settings, intent} <- [
          {%{@settings | checkout: "relative"}, @intent},
          {%{@settings | checkout: "/operator/../other"}, @intent},
          {%{@settings | checkout: nil}, @intent},
          {%{@settings | repository: "bad" <> @repo}, @intent},
          {%{@settings | repository: "../project"}, %{@intent | repository: "../project"}},
          {%{@settings | namespace: "@{-1}"}, @intent},
          {%{@settings | target: @namespace}, %{@intent | target: @namespace}},
          {%{@settings | target: "delivery"}, %{@intent | target: "delivery"}},
          {@settings, %{@intent | ref: "refs/heads/#{@target}"}},
          {@settings, %{@intent | head: "HEAD"}},
          {@settings, %{@intent | base: @head}},
          {@settings, %{@intent | tree: "unverified"}}
        ] do
      assert {:error, :invalid_candidate_git_scope} = OperatorCandidateGit.create(settings, intent, runner())
    end

    refute_received {:git, _, _}
    refute_received {:write, _, _}
  end

  defp runner(opts \\ []) do
    test = self()

    fn checkout, args ->
      case args do
        ["config" | _] ->
          send(test, {:git, checkout, args})
          reply(Keyword.get(opts, :config, ""))

        ["rev-parse", _, _, @head <> "^{commit}"] ->
          send(test, {:git, checkout, args})
          reply(Keyword.get(opts, :head, @head <> "\n"))

        ["rev-parse", _, _, @head <> "^{tree}"] ->
          send(test, {:git, checkout, args})
          reply(Keyword.get(opts, :tree, @tree <> "\n"))

        ["-c" | _] ->
          send(test, {:write, checkout, args})
          reply(Keyword.get(opts, :push, "created"))
      end
    end
  end

  defp reply(:error), do: :error
  defp reply(value), do: {:ok, value}
end
