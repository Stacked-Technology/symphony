defmodule SymphonyElixir.ValidationScopeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ValidationScope

  @components %{
    "api" => %{paths: ["api"], depends_on: ["core"]},
    "core" => %{paths: ["lib/core"], depends_on: []},
    "ui" => %{paths: ["ui"], depends_on: ["api"]},
    "docs" => %{paths: ["docs"], depends_on: []}
  }

  @suites %{
    "api-live" => %{components: ["api"], kind: :live},
    "core-check" => %{components: ["core"], kind: :deterministic},
    "docs" => %{components: ["docs"], kind: :deterministic},
    "lint" => %{components: :all, kind: :uncached},
    "ui-security" => %{components: ["ui"], kind: :security}
  }

  test "includes all reverse transitive dependents and reports deterministic-only reuse candidates" do
    assert {:selected,
            %{
              direct: ["core"],
              affected: ["api", "core", "ui"],
              suites: ["api-live", "core-check", "lint", "ui-security"],
              reuse_candidates: ["core-check"]
            }} = ValidationScope.select(["lib/core/a", "lib/core/b", "lib/core/a"], @components, @suites, [])
  end

  test "does not travel backwards to unaffected prerequisites or confuse path prefixes" do
    assert {:selected, %{affected: ["ui"], suites: ["lint", "ui-security"], reuse_candidates: []}} =
             ValidationScope.select(["ui/app.js"], @components, @suites, [])

    assert {:all, %{reason: :unknown_paths, paths: ["lib/core-old/unknown", "utils"]}} =
             ValidationScope.select(["utils", "ui/app.js", "lib/core-old/unknown"], @components, @suites, [])
  end

  test "does not ignore overlapping owners or exact file ownership" do
    graph = put_in(@components["api"].paths, ["api", "docs/POLICY.md"])

    assert {:selected, %{direct: ["api", "docs"], affected: ["api", "docs", "ui"]}} =
             ValidationScope.select(["docs/POLICY.md"], graph, @suites, [])
  end

  test "known global and repository-specific sensitive inputs broaden even if component owned" do
    paths = ["ui/package-lock.json", ".github/workflows/ci.yml", "api/platform/toolchain", "ui/app.js"]

    assert {:all, %{reason: :shared_inputs, paths: shared}} =
             ValidationScope.select(paths, @components, @suites, ["api/platform/toolchain"])

    assert shared == [".github/workflows/ci.yml", "api/platform/toolchain", "ui/package-lock.json"]
  end

  test "unknown, malformed and cyclic dependency policies broaden" do
    for graph <- [
          %{},
          :unknown,
          Map.put(@components, "bad", %{paths: ["x"]}),
          put_in(@components["ui"].depends_on, ["missing"]),
          put_in(@components["ui"].depends_on, :bad),
          put_in(@components["core"].depends_on, ["ui"]),
          put_in(@components["core"].paths, ["./core"]),
          put_in(@components["core"].paths, []),
          Map.put(@components, "", @components["core"])
        ] do
      assert {:all, %{reason: :invalid_graph, paths: []}} =
               ValidationScope.select(["ui/app.js"], graph, @suites, [])
    end
  end

  test "invalid or incomplete suites require known full validation instead of a partial best guess" do
    for suites <- [
          %{},
          :unknown,
          Map.put(@suites, "bad", %{components: :all}),
          put_in(@suites["lint"].kind, :unknown),
          put_in(@suites["lint"].components, ["missing"]),
          put_in(@suites["lint"].components, []),
          Map.drop(@suites, ["docs", "lint"])
        ] do
      assert {:all, %{reason: :invalid_suites, paths: []}} =
               ValidationScope.select(["ui/app.js"], @components, suites, [])
    end
  end

  test "fails safe for missing, empty, malformed or uncanonical path evidence" do
    for paths <- [
          nil,
          [],
          [nil],
          ["/ui"],
          ["ui//app.js"],
          ["ui/../api/main"],
          ["ui\\app.js"],
          [<<"ui", 0>>],
          [<<255>>],
          ["ui/app.js" | :improper]
        ] do
      assert {:all, %{reason: :inexact_paths, paths: []}} =
               ValidationScope.select(paths, @components, @suites, [])
    end

    assert {:all, %{reason: :invalid_global_paths, paths: []}} =
             ValidationScope.select(["ui/app.js"], @components, @suites, ["../outside"])
  end
end
