defmodule SymphonyElixir.GitHub.BranchNameTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.BranchName

  test "uses literal Git branch names rather than an alphanumeric whitelist" do
    for branch <- ["integration", "release/v1.2", "release/météo", "release/100%"] do
      assert BranchName.valid?(branch)
    end
  end

  test "rejects tokens and malformed refs without normalizing or expanding them" do
    for branch <- [nil, :main, "", "HEAD", "@{-1}", "-main", "a//b", "a/../b", "a.lock", "a?b", "a b", <<0>>, <<255>>] do
      refute BranchName.valid?(branch)
    end
  end

  @tag :tmp_dir
  test "does not accept an unverified branch when Git is unavailable", %{tmp_dir: empty_path} do
    path = System.fetch_env!("PATH")
    System.put_env("PATH", empty_path)

    try do
      refute BranchName.valid?("release/v1.2")
    after
      System.put_env("PATH", path)
    end
  end
end
