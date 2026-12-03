defmodule SymphonyElixir.GitHub.BranchName do
  @moduledoc false

  @doc "Validate the literal short name of a branch, without expanding checkout shorthand."
  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value) and value != "HEAD" do
    String.valid?(value) and not String.starts_with?(value, "-") and
      not String.contains?(value, <<0>>) and git_ref_valid?("refs/heads/" <> value)
  end

  def valid?(_value), do: false

  defp git_ref_valid?(ref) do
    match?({_, 0}, System.cmd("git", ["check-ref-format", ref], stderr_to_stdout: true))
  rescue
    ErlangError -> false
  end
end
