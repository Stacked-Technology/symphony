defmodule SymphonyElixir.BatchIsolationTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.BatchIsolation

  test "revalidates an entirely passing batch in its original order" do
    validate = recording(fn _ -> :ok end)

    assert BatchIsolation.run([:b, :a], validate, 2) ==
             {:ok, %{changesets: [:b, :a], excluded: [], validations: 2}}

    assert_attempts([[:b, :a], [:b, :a]])
  end

  test "isolates a bad singleton and revalidates the remaining changes together" do
    validate =
      recording(fn
        [:bad] -> {:error, :single_failure}
        changesets -> if :bad in changesets, do: {:error, :batch_failure}, else: :ok
      end)

    assert BatchIsolation.run([:a, :bad, :b, :c], validate, 7) ==
             {:ok, %{changesets: [:a, :b, :c], excluded: [bad: {:fails_alone, :single_failure}], validations: 7}}

    assert_attempts([[:a, :bad, :b, :c], [:a, :bad], [:a], [:a, :bad], [:bad], [:a, :b, :c], [:a, :b, :c]])
  end

  test "isolates a pair-only failure across halves by deferring the later change" do
    validate =
      recording(fn changesets ->
        if :a in changesets and :c in changesets, do: {:error, :incompatible}, else: :ok
      end)

    assert BatchIsolation.run([:a, :b, :c, :d], validate, 7) ==
             {:ok, %{changesets: [:a, :b, :d], excluded: [c: {:interaction, [:a, :b], :incompatible}], validations: 7}}

    assert_attempts([[:a, :b, :c, :d], [:a, :b], [:a, :b, :c, :d], [:a, :b, :c], [:c], [:a, :b, :d], [:a, :b, :d]])
  end

  test "rejects the exact retained combination if its fresh check fails" do
    combination_checks = :counters.new(1, [])

    validate =
      recording(fn
        [:a, :b] ->
          :counters.add(combination_checks, 1, 1)
          if :counters.get(combination_checks, 1) == 1, do: :ok, else: {:error, :final_failure}

        [:a] ->
          :ok

        _changesets ->
          {:error, :bad_change}
      end)

    assert BatchIsolation.run([:a, :bad, :b], validate, 7) == {:error, {:final_validation_failed, :final_failure, 7}}
    assert_attempts([[:a, :bad, :b], [:a], [:a, :bad, :b], [:a, :bad], [:bad], [:a, :b], [:a, :b]])
  end

  test "enforces the budget for both singleton diagnosis and final revalidation" do
    validate = recording(fn changesets -> if :bad in changesets, do: {:error, :bad_change}, else: :ok end)

    assert BatchIsolation.run([:a, :bad], validate, 3) == {:error, {:budget_exhausted, 3}}
    assert_attempts([[:a, :bad], [:a], [:a, :bad]])

    assert BatchIsolation.run([:a, :bad], validate, 4) == {:error, {:budget_exhausted, 4}}
    assert_attempts([[:a, :bad], [:a], [:a, :bad], [:bad]])
  end

  test "reports all exclusions in input order when nothing passes" do
    validate = recording(fn changesets -> {:error, changesets} end)

    assert BatchIsolation.run([:b, :a], validate, 3) ==
             {:error, {:no_passing_changesets, [b: {:fails_alone, [:b]}, a: {:fails_alone, [:a]}], 3}}

    assert_attempts([[:b, :a], [:b], [:a]])
  end

  test "rejects an empty, improper, or duplicate batch and an invalid budget or validator" do
    validate = recording(fn _ -> :ok end)

    assert BatchIsolation.run([], validate, 2) == {:error, :invalid_request}
    assert BatchIsolation.run([:a | :b], validate, 2) == {:error, :invalid_request}
    assert BatchIsolation.run([:a, :a], validate, 2) == {:error, :invalid_request}
    assert BatchIsolation.run([:a], validate, 0) == {:error, :invalid_request}
    assert BatchIsolation.run([:a], :not_a_validator, 2) == {:error, :invalid_request}
    assert_attempts([])
  end

  test "stops on inconclusive checks instead of blaming a changeset" do
    validate =
      recording(fn
        [:a, :b] -> {:error, :candidate_failure}
        [:a] -> {:unavailable, :runner_offline}
      end)

    assert BatchIsolation.run([:a, :b], validate, 8) ==
             {:error, {:validation_unavailable, :runner_offline, 2}}

    assert_attempts([[:a, :b], [:a]])
  end

  test "rejects an unknown validator response without attempting release" do
    validate = recording(fn _ -> :unknown end)

    assert BatchIsolation.run([:a], validate, 2) == {:error, {:invalid_validation_result, 1}}
    assert_attempts([[:a]])
  end

  defp recording(validate) do
    fn changesets ->
      send(self(), {:validation, changesets})
      validate.(changesets)
    end
  end

  defp assert_attempts(expected) do
    for candidate <- expected do
      assert_received {:validation, actual}
      assert actual == candidate
    end

    refute_received {:validation, _}
  end
end
