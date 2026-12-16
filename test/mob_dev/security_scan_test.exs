defmodule MobDev.SecurityScanTest do
  use ExUnit.Case, async: true

  alias MobDev.SecurityScan
  alias MobDev.SecurityScan.{Finding, LayerResult, Report}

  @moduletag :tmp_dir

  defmodule ErtsLayer do
    @behaviour MobDev.SecurityScan.Layer

    @impl true
    def name, do: :erts_layer

    @impl true
    def run(_opts) do
      %LayerResult{
        name: :erts_layer,
        status: :ok,
        findings: [
          %Finding{id: "CVE-2026-1", severity: :high, package: "otp/erts", layer: :erts_layer}
        ]
      }
    end
  end

  defmodule SentinelLayer do
    @behaviour MobDev.SecurityScan.Layer

    @impl true
    def name, do: :sentinel_layer

    @impl true
    def run(opts) do
      send(opts[:test_pid], :layer_ran)
      %LayerResult{name: :sentinel_layer, status: :ok}
    end
  end

  defp write_mob_exs(dir, accept) do
    File.write!(Path.join(dir, "mob.exs"), """
    import Config

    config :mob_dev, security_scan: [accept: #{accept}]
    """)
  end

  describe "run/1 and the accept list" do
    test "reads the list from mob.exs in :project_root", %{tmp_dir: dir} do
      write_mob_exs(dir, ~s|[%{id: "CVE-2026-1", reason: "no dist", until: ~D[2027-01-31]}]|)

      report =
        SecurityScan.run(layers: [ErtsLayer], project_root: dir, today: ~D[2026-12-12])

      assert [%Finding{id: "CVE-2026-1", reason: "no dist"}] = Report.accepted_findings(report)
      assert Report.worst_severity(report) == :none
    end

    test "an entry past its date no longer accepts", %{tmp_dir: dir} do
      write_mob_exs(dir, ~s|[%{id: "CVE-2026-1", reason: "no dist", until: ~D[2027-01-31]}]|)

      report =
        SecurityScan.run(layers: [ErtsLayer], project_root: dir, today: ~D[2027-02-01])

      assert Report.accepted_findings(report) == []
      assert Report.severity_counts(report).high == 2
    end

    test "without mob.exs the report has only the scan's layers", %{tmp_dir: dir} do
      report = SecurityScan.run(layers: [ErtsLayer], project_root: dir)

      assert Enum.map(report.layers, & &1.name) == [:erts_layer]
      assert Report.severity_counts(report).high == 1
    end

    test ":mob_config is used instead of the file", %{tmp_dir: dir} do
      write_mob_exs(dir, "[]")

      report =
        SecurityScan.run(
          layers: [ErtsLayer],
          project_root: dir,
          today: ~D[2026-12-12],
          mob_config: [
            security_scan: [
              accept: [%{id: "CVE-2026-1", reason: "no dist", until: ~D[2027-01-31]}]
            ]
          ]
        )

      assert [%Finding{id: "CVE-2026-1"}] = Report.accepted_findings(report)
    end

    test "an invalid list raises before any layer runs", %{tmp_dir: dir} do
      write_mob_exs(dir, ~s|[%{id: "CVE-2026-1", until: ~D[2027-01-31]}]|)

      assert_raise Mix.Error, ~r/reason is required/, fn ->
        SecurityScan.run(layers: [SentinelLayer], project_root: dir, test_pid: self())
      end

      refute_received :layer_ran
    end
  end
end
