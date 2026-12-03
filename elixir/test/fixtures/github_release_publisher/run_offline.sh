#!/bin/sh
set -eu

cd "$(dirname "$0")/../../.."
mkdir -p _build
fixture_build=$(mktemp -d "$PWD/_build/github-release-fixture.XXXXXX")
trap 'rm -r "$fixture_build"' EXIT
trap 'exit 1' HUP INT TERM

erlc -o "$fixture_build" deps/telemetry/src/*.erl deps/mint/src/*.erl
cp deps/telemetry/src/telemetry.app.src "$fixture_build/telemetry.app"

# Load only the preseeded dependencies needed for this test. Mint reads its
# own project version at compile time. No Mix dependency or application tasks
# are needed, so the proof runs even with all sockets disabled.
elixir -pa "$fixture_build" -e '
  Mix.start()
  sources = Path.wildcard("deps/{jason,hpax,mint}/lib/**/*.ex") |> Enum.map(&Path.expand/1)
  [output] = System.argv()

  Mix.Project.in_project(:mint, "deps/mint", [], fn _project ->
    case Kernel.ParallelCompiler.compile_to_path(sources, output, return_diagnostics: true) do
      {:ok, _, _} -> :ok
      {:error, _, _} -> System.halt(1)
    end
  end)
' -- "$fixture_build"

elixir -pa "$fixture_build" \
  -r lib/symphony_elixir/release_coordinator.ex \
  -r lib/symphony_elixir/github/release_publisher.ex \
  -r lib/symphony_elixir/github/release_publisher/fixture_http.ex \
  -r lib/symphony_elixir/github/release_publisher/fixture_transport.ex \
  -e '
    {:ok, _} = Application.ensure_all_started(:telemetry)
    ExUnit.start(timeout: 8_000)
    Enum.each(System.argv(), &Code.require_file/1)
  ' -- \
  test/github_release_fixture_transport_test.exs \
  test/github_release_publisher_test.exs \
  test/release_coordinator_test.exs
