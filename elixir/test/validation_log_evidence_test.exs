defmodule SymphonyElixir.ValidationLogEvidenceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ValidationLogEvidence

  test "a missing sink or failed registration leaves only the original terminal evidence" do
    evidence = %{exit_code: 1, command_id: "unit"}

    assert ValidationLogEvidence.capture(nil, evidence, nil) == evidence

    owner = self()

    capture = fn key, captured, bytes ->
      send(owner, {:capture, key, captured, bytes})
      :error
    end

    assert ValidationLogEvidence.capture(capture, evidence, [" output", "bounded"]) == evidence
    assert_received {:capture, key, ^evidence, "bounded output"}
    assert ValidationLogEvidence.reference?(key)
  end
end
