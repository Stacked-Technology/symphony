defmodule SymphonyElixir.TrustedAdapterCommandTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TrustedAdapterCommand, as: Adapter

  require Adapter

  setup do
    dir = Path.join(System.tmp_dir!(), "trusted-command-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    launcher = Path.join(dir, "adapter")

    %{
      plan: %{
        launcher: launcher,
        owner_uid: File.stat!(dir).uid,
        guard: fn ^launcher -> :ok end,
        operations: ["snapshot", "create_receipt"],
        timeout_ms: 2_000,
        max_input_bytes: 1024,
        max_output_bytes: 1024
      }
    }
  end

  test "uses a single fixed argv operation and exchanges JSON through stdin", %{plan: plan} do
    fixture(plan, """
    IFS= read -r line || exit 1
    test "$#" = 1 && test "$1" = snapshot && test "$HOME" = /dev/null &&
    test -z "$USER" && printf '%s\\n' "$line"
    """)

    payload = %{"operation" => "different; value stays data", "value" => ["quoted\nvalue", 42]}
    assert Adapter.run(plan, "snapshot", payload) == {:ok, payload}
  end

  test "does not run invalid operations, plans, or inputs", %{plan: plan} do
    assert Adapter.run(plan, "snapshot", ["not an object"]) == {:error, :invalid_adapter_request}
    assert Adapter.run(%{}, "snapshot", %{}) == {:error, :invalid_adapter_request}
    assert Adapter.run(%{plan | operations: :snapshot}, "snapshot", %{}) == {:error, :invalid_adapter_request}
    assert Adapter.run(%{plan | operations: ["-x"]}, "-x", %{}) == {:error, :invalid_adapter_request}
    assert Adapter.run(%{plan | launcher: "/bin/sh"}, "snapshot", %{}) == {:error, :invalid_adapter_request}
    assert Adapter.run(plan, "missing", %{}) == {:error, :invalid_adapter_request}
    assert Adapter.run(%{plan | max_input_bytes: 2}, "snapshot", %{}) == {:error, :invalid_adapter_request}
    assert Adapter.run(plan, "snapshot", %{"not_json" => self()}) == {:error, :invalid_adapter_request}
  end

  test "requires exact operator file ownership, regular type and trusted deployment guard", %{plan: plan} do
    assert Adapter.run(plan, "snapshot", %{}) == {:error, :launcher_unverified}
    fixture(plan, "true")
    assert Adapter.run(%{plan | owner_uid: plan.owner_uid + 1}, "snapshot", %{}) == {:error, :launcher_unverified}
    assert Adapter.run(%{plan | guard: fn _ -> :error end}, "snapshot", %{}) == {:error, :launcher_unverified}
    File.chmod!(plan.launcher, 0o722)
    assert Adapter.run(plan, "snapshot", %{}) == {:error, :launcher_unverified}
    File.rm!(plan.launcher)
    File.ln_s!("/usr/bin/printf", plan.launcher)
    assert Adapter.run(plan, "snapshot", %{}) == {:error, :launcher_unverified}
  end

  test "only known launcher refusal reasons are diagnostic" do
    assert Adapter.is_launcher_refusal(:launcher_missing)
    refute Adapter.is_launcher_refusal("arbitrary subprocess output")
  end

  test "reports a filesystem error without returning the path", %{plan: plan} do
    fixture(plan, "true")
    bad_parent = %{plan | launcher: Path.join(plan.launcher, "child")}

    assert Adapter.run_diagnostic(bad_parent, "snapshot", %{}) ==
             {:error, {:launcher_unverified, :launcher_check_failed}}
  end

  test "explains an operator guard refusing a mode without starting the launcher", %{plan: plan} do
    fixture(plan, ~s(printf '{}\n'))
    strict_guard = fn path -> if Bitwise.band(File.stat!(path).mode, 0o777) == 0o700, do: :ok, else: :error end
    strict = %{plan | guard: strict_guard}
    File.chmod!(plan.launcher, 0o755)
    assert Adapter.run_diagnostic(strict, "snapshot", %{}) == {:error, {:launcher_unverified, :launcher_guard_rejected}}
    assert Adapter.run(strict, "snapshot", %{}) == {:error, :launcher_unverified}
    File.chmod!(plan.launcher, 0o700)
    assert Adapter.run_diagnostic(strict, "snapshot", %{}) == {:ok, %{}}
  end

  test "holds unknown on nonzero, malformed, unexpected shape or oversized output", %{plan: plan} do
    for script <- [
          ~s(printf '{}\n'; exit 1),
          ~s(printf 'warning\n' >&2; printf '{}\n'),
          ~s(printf '[]\n'),
          ~s(printf 'invalid\n'),
          ~s(/usr/bin/head -c 2000 /dev/zero)
        ] do
      fixture(plan, "IFS= read -r unused || exit 1\n" <> script)
      assert Adapter.run(plan, "create_receipt", %{}) == {:hold, :unknown}
    end
  end

  test "deadline and owner death do not feed a retry", %{plan: plan} do
    fixture(plan, "IFS= read -r unused || exit 1\nexec /bin/sleep 1")
    assert Adapter.run(%{plan | timeout_ms: 25}, "create_receipt", %{}) == {:hold, :unknown}
    assert Adapter.run(%{plan | guard: fn _ -> exit(:normal) end}, "create_receipt", %{}) == {:hold, :unknown}
  end

  defp fixture(plan, body) do
    File.write!(plan.launcher, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(plan.launcher, 0o700)
  end
end
