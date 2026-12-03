defmodule SymphonyElixir.Codex.IssueProfile do
  @moduledoc """
  Pin an explicitly opted-in Linear issue to operator-configured Codex choices.
  Ordinary issue labels do not override the worker's existing defaults.
  """

  alias SymphonyElixir.Tracker.Issue

  @enforce_keys [:model, :effort, :service_tier]
  defstruct [:model, :effort, :service_tier]

  @type t :: %__MODULE__{model: String.t(), effort: String.t(), service_tier: String.t()}
  @type reason :: :ambiguous_codex_profiles | :fast_requires_codex_profile | :fast_not_enabled_for_codex_profile

  @doc "Check the opt-in fields without resolving aliases or discovering models."
  @spec config_error(term(), term()) :: String.t() | nil
  def config_error(profiles, fast_label), do: profiles_error(profiles) || fast_error(profiles, fast_label)

  defp profiles_error(profiles) do
    cond do
      not is_map(profiles) or map_size(profiles) > 64 ->
        "must be a map of at most 64 label profiles"

      not Enum.all?(profiles, fn {name, profile} -> label?(name) and profile?(profile) end) ->
        "each label needs an exact model and effort; fast_tier is optional"

      not unique_labels?(Map.keys(profiles)) ->
        "profile labels must be unique ignoring case and surrounding whitespace"

      true ->
        nil
    end
  end

  defp fast_error(profiles, fast_label) do
    cond do
      not is_nil(fast_label) and not label?(fast_label) ->
        "fast_label must be a nonblank label"

      not is_nil(fast_label) and Enum.any?(Map.keys(profiles), &(normalize(&1) == normalize(fast_label))) ->
        "fast_label must be separate from all profile labels"

      not fast_settings?(profiles, fast_label) ->
        "fast_label and a fast_tier on at least one profile must be configured together"

      true ->
        nil
    end
  end

  @doc "Resolve one profile from the originally claimed issue, before launching a worker."
  @spec resolve(term(), term(), map()) :: {:ok, t() | nil} | {:error, reason()}
  def resolve(%Issue{labels: labels}, "linear", %{label_profiles: profiles, fast_label: fast_label})
      when map_size(profiles) > 0 do
    issue_labels = MapSet.new(labels, &normalize/1)
    selected = for {name, profile} <- profiles, MapSet.member?(issue_labels, normalize(name)), do: profile
    choose(selected, fast_label != nil and MapSet.member?(issue_labels, normalize(fast_label)))
  end

  def resolve(_, _, _), do: {:ok, nil}

  defp choose([], false), do: {:ok, nil}
  defp choose([], true), do: {:error, :fast_requires_codex_profile}

  defp choose([%{"model" => model, "effort" => effort} = profile], fast?) do
    case if(fast?, do: Map.get(profile, "fast_tier"), else: "default") do
      nil -> {:error, :fast_not_enabled_for_codex_profile}
      tier -> {:ok, %__MODULE__{model: model, effort: effort, service_tier: tier}}
    end
  end

  defp choose(_, _), do: {:error, :ambiguous_codex_profiles}

  defp profile?(%{"model" => model, "effort" => effort} = profile) do
    exact_model?(model) and token?(effort) and
      case Map.fetch(profile, "fast_tier") do
        :error -> map_size(profile) == 2
        {:ok, tier} -> map_size(profile) == 3 and token?(tier) and tier not in ["default", "standard"]
      end
  end

  defp profile?(_), do: false

  defp exact_model?(model) do
    token?(model) and not Regex.match?(~r/(?:\A|[._-])latest(?:\z|[._-])/i, model)
  end

  defp token?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/, value)

  defp fast_settings?(profiles, fast_label) do
    Enum.any?(profiles, fn {_, profile} -> Map.has_key?(profile, "fast_tier") end) == not is_nil(fast_label)
  end

  defp label?(value) do
    is_binary(value) and byte_size(value) in 1..128 and String.valid?(value) and normalize(value) != "" and
      not Regex.match?(~r/[\x00-\x1f\x7f]/u, value)
  end

  defp unique_labels?(labels), do: Enum.uniq_by(labels, &normalize/1) == labels

  defp normalize(label) when is_binary(label), do: label |> String.trim() |> String.downcase()
end
