defmodule Mix.Tasks.Mob.Release.SecurityGateTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Mob.Release, as: ReleaseTask
  alias MobDev.SecurityScan.{AcceptList, Finding, LayerResult, Report}

  @today ~D[2026-12-12]

  defp entry(id, until \\ ~D[2027-01-31]),
    do: %{id: id, reason: "no distribution", until: until, package: nil}

  defp report(findings) do
    %Report{
      started_at: ~U[2026-12-12 00:00:00Z],
      finished_at: ~U[2026-12-12 00:00:01Z],
      project_root: "/p",
      layers: [%LayerResult{name: :bundled_runtime, status: :ok, findings: findings}]
    }
  end

  describe "security_gate_accepted_lines/1" do
    test "names each accepted finding, its date and its reason" do
      accepted = %Finding{
        id: "CVE-2026-1",
        severity: :high,
        package: "otp/erts",
        accepted: true,
        reason: "no Erlang distribution in a release",
        until: ~D[2027-01-31]
      }

      open = %Finding{id: "CVE-2026-9", severity: :low, package: "openssl"}

      assert ReleaseTask.security_gate_accepted_lines(report([accepted, open])) == [
               "  accepted: high otp/erts CVE-2026-1 until 2027-01-31: " <>
                 "no Erlang distribution in a release"
             ]
    end

    test "is empty when nothing is accepted" do
      assert ReleaseTask.security_gate_accepted_lines(report([%Finding{severity: :low}])) == []
    end
  end

  describe "security_gate_verdict/1" do
    @high %Finding{id: "CVE-2026-1", severity: :high, package: "otp/erts"}

    test "aborts on a critical, high or medium finding, not on a low one" do
      for severity <- [:critical, :high, :medium] do
        assert ReleaseTask.security_gate_verdict(report([%{@high | severity: severity}])) ==
                 {:abort, 1}
      end

      assert ReleaseTask.security_gate_verdict(report([%{@high | severity: :low}])) ==
               {:pass, []}
    end

    test "passes on an accepted finding and prints it" do
      annotated = AcceptList.annotate(report([@high]), [entry("CVE-2026-1")], @today)

      assert ReleaseTask.security_gate_verdict(annotated) ==
               {:pass, ["  accepted: high otp/erts CVE-2026-1 until 2027-01-31: no distribution"]}
    end

    test "aborts on an expired entry: its finding counts again, and so does the entry" do
      annotated =
        AcceptList.annotate(report([@high]), [entry("CVE-2026-1", ~D[2026-12-11])], @today)

      assert ReleaseTask.security_gate_verdict(annotated) == {:abort, 2}
    end

    test "passes on an entry that matches nothing, and prints its ⚠ note" do
      annotated = AcceptList.annotate(report([]), [entry("CVE-1999-1")], @today)

      assert {:pass, ["  accept_list: ⚠ accept-list entry CVE-1999-1 " <> _]} =
               ReleaseTask.security_gate_verdict(annotated)
    end

    test "prints the ⚠ notes of the scan's own layers" do
      layer = %LayerResult{
        name: :bundled_runtime,
        status: :ok,
        notes: ["all current", "⚠ advisory data unavailable"]
      }

      assert ReleaseTask.security_gate_verdict(%{report([]) | layers: [layer]}) ==
               {:pass, ["  bundled_runtime: ⚠ advisory data unavailable"]}
    end
  end
end
