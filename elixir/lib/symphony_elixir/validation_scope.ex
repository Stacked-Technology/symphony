defmodule SymphonyElixir.ValidationScope do
  @moduledoc """
  Select affected validation suites using trusted repository configuration.
  Use policy from the trusted target, not the candidate being validated.

  Pass the exact changed repository-relative paths, including both sides of
  renames. Paths in config match whole path segments (a file or subtree).
  Dependencies point from each component to components it consumes. Suites
  can declare a component list or `:all`, and must declare their execution
  kind. A broad result instructs the caller to use its complete trusted test
  plan, not a potentially incomplete or invalid copy of the declarations.

  This module does not execute or cache any suite. Reuse candidates still
  require a complete deterministic input identity and an authentic receipt.
  Live and security suites are never reuse candidates.
  """

  @shared_paths [".github", ".gitlab-ci.yml", ".circleci", "Jenkinsfile"]
  @shared_names ~w(.tool-versions .node-version .python-version .ruby-version mise.toml
                   package-lock.json npm-shrinkwrap.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb
                   Cargo.lock Gemfile.lock go.sum go.mod mix.lock uv.lock poetry.lock
                   Pipfile.lock composer.lock)

  @type reason ::
          :inexact_paths | :invalid_graph | :invalid_suites | :invalid_global_paths | :shared_inputs | :unknown_paths

  @type selection ::
          {:all, %{reason: reason(), paths: [String.t()]}}
          | {:selected,
             %{
               suites: [String.t()],
               reuse_candidates: [String.t()],
               direct: [String.t()],
               affected: [String.t()]
             }}

  @doc "Return a narrow selection and its evidence, or require the full test plan."
  @spec select(term(), term(), term(), term()) :: selection()
  def select(changed, components, suites, global_paths) do
    with true <- paths?(changed, false),
         {:ok, graph} <- graph(components),
         :ok <- validate_global_paths(global_paths),
         {:ok, suites} <- suites(suites, graph) do
      select_exact(Enum.uniq(changed), graph, suites, global_paths)
    else
      false -> broad(:inexact_paths)
      {:error, reason} -> broad(reason)
    end
  end

  defp validate_global_paths(paths) do
    if paths?(paths, true), do: :ok, else: {:error, :invalid_global_paths}
  end

  defp select_exact(changed, graph, suites, global_paths) do
    case Enum.filter(changed, &shared?(&1, global_paths)) do
      [] -> classify_paths(changed, graph, suites)
      shared -> broad(:shared_inputs, shared)
    end
  end

  defp classify_paths(changed, graph, suites) do
    {direct, unknown} =
      Enum.reduce(changed, {[], []}, fn path, {direct, unknown} ->
        matched = for {name, %{paths: prefixes}} <- graph, under_any?(path, prefixes), do: name
        if matched == [], do: {direct, [path | unknown]}, else: {matched ++ direct, unknown}
      end)

    if unknown == [] do
      result(graph, suites, Enum.sort(Enum.uniq(direct)))
    else
      broad(:unknown_paths, unknown)
    end
  end

  defp result(graph, suites, direct) do
    affected = graph |> expand(Map.new(direct, &{&1, true})) |> Map.keys() |> Enum.sort()

    selected =
      for {name, %{components: scope, kind: kind}} <- suites, covers_any?(scope, affected), do: {name, kind}

    {:selected,
     %{
       suites: selected |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
       reuse_candidates: for({name, :deterministic} <- Enum.sort(selected), do: name),
       direct: direct,
       affected: affected
     }}
  end

  defp covers_any?(:all, _affected), do: true
  defp covers_any?(scope, affected), do: Enum.any?(affected, &Enum.member?(scope, &1))

  defp expand(graph, affected) do
    next =
      Map.reject(graph, fn {name, %{depends_on: deps}} ->
        is_map_key(affected, name) or not Enum.any?(deps, &is_map_key(affected, &1))
      end)

    if map_size(next) == 0 do
      affected
    else
      expand(graph, Map.merge(affected, Map.new(next, fn {name, _} -> {name, true} end)))
    end
  end

  defp graph(graph) when is_map(graph) and map_size(graph) > 0 do
    if Enum.all?(graph, &component?(&1, graph)) and acyclic?(graph) do
      {:ok, graph}
    else
      {:error, :invalid_graph}
    end
  end

  defp graph(_), do: {:error, :invalid_graph}

  defp component?({name, %{paths: paths, depends_on: deps} = component}, graph)
       when map_size(component) == 2 do
    name?(name) and paths?(paths, false) and members?(deps, graph, true)
  end

  defp component?(_, _), do: false

  defp acyclic?(graph) when map_size(graph) == 0, do: true

  defp acyclic?(graph) do
    remaining =
      Map.filter(graph, fn {_name, %{depends_on: deps}} ->
        Enum.any?(deps, &is_map_key(graph, &1))
      end)

    map_size(remaining) < map_size(graph) and acyclic?(remaining)
  end

  defp suites(suites, graph) when is_map(suites) and map_size(suites) > 0 do
    if Enum.all?(suites, &suite?(&1, graph)) and covered?(graph, suites) do
      {:ok, suites}
    else
      {:error, :invalid_suites}
    end
  end

  defp suites(_, _), do: {:error, :invalid_suites}

  defp suite?({name, %{components: scope, kind: kind} = suite}, graph) when map_size(suite) == 2 do
    name?(name) and kind in [:deterministic, :live, :security, :uncached] and
      (scope == :all or members?(scope, graph, false))
  end

  defp suite?(_, _), do: false

  defp covered?(graph, suites) do
    Enum.all?(graph, fn {name, _} ->
      Enum.any?(suites, fn {_, %{components: scope}} -> covers_any?(scope, [name]) end)
    end)
  end

  defp members?(values, graph, empty?) when is_list(values) do
    proper_all?(values, &is_map_key(graph, &1), empty?)
  end

  defp members?(_, _, _), do: false

  defp paths?(paths, empty?) when is_list(paths), do: proper_all?(paths, &path?/1, empty?)
  defp paths?(_, _), do: false

  defp proper_all?([], _, empty?), do: empty?
  defp proper_all?([item | rest], check, _), do: check.(item) and proper_all?(rest, check, true)
  defp proper_all?(_, _, _), do: false

  defp path?(path) when is_binary(path) do
    String.valid?(path) and not String.contains?(path, [<<0>>, "\\"]) and
      not Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."]))
  end

  defp path?(_), do: false

  defp name?(name), do: is_binary(name) and byte_size(name) > 0

  defp shared?(path, global_paths) do
    Path.basename(path) in @shared_names or under_any?(path, @shared_paths ++ global_paths)
  end

  defp under_any?(path, prefixes) do
    Enum.any?(prefixes, &(path == &1 or String.starts_with?(path, &1 <> "/")))
  end

  defp broad(reason, paths \\ []), do: {:all, %{reason: reason, paths: Enum.sort(paths)}}
end
