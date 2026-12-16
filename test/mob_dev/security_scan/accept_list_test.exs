defmodule MobDev.SecurityScan.AcceptListTest do
  use ExUnit.Case, async: true

  alias MobDev.SecurityScan.{AcceptList, Finding, LayerResult, Report}

  @moduletag :tmp_dir

  @today ~D[2026-12-12]

  defp entry(overrides \\ %{}) do
    Map.merge(
      %{id: "CVE-2026-1", reason: "no distribution", until: ~D[2027-01-31], package: nil},
      overrides
    )
  end

  defp finding(overrides \\ []) do
    struct!(
      %Finding{
        id: "CVE-2026-1",
        severity: :high,
        package: "otp/erts",
        version: "17.1.1",
        layer: :bundled_runtime
      },
      overrides
    )
  end

  defp report(findings) do
    %Report{
      started_at: ~U[2026-12-12 00:00:00Z],
      finished_at: ~U[2026-12-12 00:00:01Z],
      project_root: "/p",
      layers: [%LayerResult{name: :bundled_runtime, status: :ok, findings: findings}]
    }
  end

  defp accept(config), do: [security_scan: [accept: config]]

  defp accept_layer(%Report{layers: layers}), do: Enum.find(layers, &(&1.name == :accept_list))

  describe "parse!/1" do
    test "no security_scan key, or no accept key, is an empty list" do
      assert AcceptList.parse!([]) == []
      assert AcceptList.parse!(security_scan: []) == []
    end

    test "returns each entry with package nil when not given" do
      raw = [
        %{id: "CVE-2026-1", reason: "no distribution", until: ~D[2027-01-31]},
        %{id: "CVE-2026-2", reason: "macOS only", until: ~D[2027-02-28], package: "otp/erts"}
      ]

      assert AcceptList.parse!(accept(raw)) == [
               %{
                 id: "CVE-2026-1",
                 reason: "no distribution",
                 until: ~D[2027-01-31],
                 package: nil
               },
               %{
                 id: "CVE-2026-2",
                 reason: "macOS only",
                 until: ~D[2027-02-28],
                 package: "otp/erts"
               }
             ]
    end

    test "id, reason and until are each required" do
      full = %{id: "CVE-2026-1", reason: "no distribution", until: ~D[2027-01-31]}

      for key <- [:id, :reason, :until] do
        assert_raise Mix.Error, ~r/accept entry 1 .*#{key} is required/, fn ->
          AcceptList.parse!(accept([Map.delete(full, key)]))
        end
      end
    end

    test "a blank reason is refused" do
      assert_raise Mix.Error, ~r/reason must not be empty/, fn ->
        AcceptList.parse!(accept([%{id: "CVE-2026-1", reason: "  ", until: ~D[2027-01-31]}]))
      end
    end

    test "until must be a Date, not a string" do
      assert_raise Mix.Error, ~r/accept entry 2 .*until must be a date/, fn ->
        AcceptList.parse!(
          accept([
            %{id: "CVE-2026-1", reason: "r", until: ~D[2027-01-31]},
            %{id: "CVE-2026-2", reason: "r", until: "2027-01-31"}
          ])
        )
      end
    end

    test "a misspelled key is refused, not ignored" do
      assert_raise Mix.Error, ~r/unknown key\(s\) \[:pakage\]/, fn ->
        AcceptList.parse!(
          accept([%{id: "CVE-2026-1", reason: "r", until: ~D[2027-01-31], pakage: "otp/erts"}])
        )
      end
    end

    test "an entry that is not a map is refused" do
      assert_raise Mix.Error, ~r/must be a map with id, reason and until/, fn ->
        AcceptList.parse!(accept(["CVE-2026-1"]))
      end
    end

    test "accept must be a list" do
      assert_raise Mix.Error, ~r/accept must be a list of maps/, fn ->
        AcceptList.parse!(accept(%{id: "CVE-2026-1"}))
      end
    end

    test "the same id and package twice is refused" do
      one = %{id: "CVE-2026-1", reason: "r", until: ~D[2027-01-31]}

      assert_raise Mix.Error, ~r/accept lists CVE-2026-1 more than once/, fn ->
        AcceptList.parse!(accept([one, %{one | reason: "other"}]))
      end
    end

    test "an unknown security_scan option is refused" do
      assert_raise Mix.Error, ~r/unknown security_scan option\(s\): \[:acept\]/, fn ->
        AcceptList.parse!(security_scan: [acept: []])
      end
    end

    test "accept given twice is refused, not read as its first value" do
      assert_raise Mix.Error, ~r/option\(s\) given more than once: \[:accept\]/, fn ->
        AcceptList.parse!(security_scan: [accept: [], accept: []])
      end
    end

    test "security_scan must be a keyword list" do
      assert_raise Mix.Error, ~r/security_scan must be a keyword list/, fn ->
        AcceptList.parse!(security_scan: %{accept: []})
      end
    end

    test "id and package must be non-blank strings" do
      full = %{id: "CVE-2026-1", reason: "r", until: ~D[2027-01-31]}

      for {key, value, message} <- [
            {:id, :"CVE-2026-1", "id must be a string"},
            {:id, " ", "id must not be empty"},
            {:package, :plug, "package must be a string"},
            {:package, "", "package must not be empty"}
          ] do
        assert_raise Mix.Error, ~r/accept entry 1 .*#{message}/, fn ->
          AcceptList.parse!(accept([Map.put(full, key, value)]))
        end
      end
    end

    test "a reason on several lines is refused" do
      assert_raise Mix.Error, ~r/reason must be a single line/, fn ->
        AcceptList.parse!(
          accept([%{id: "CVE-2026-1", reason: "no\ndistribution", until: ~D[2027-01-31]}])
        )
      end
    end

    test "a struct is not an entry" do
      assert_raise Mix.Error, ~r/must be a map with id, reason and until/, fn ->
        AcceptList.parse!(accept([~D[2027-01-31]]))
      end
    end

    test "the same id twice for one package is refused; with and without a package is not" do
      erts = %{id: "CVE-2026-1", package: "otp/erts", reason: "r", until: ~D[2027-01-31]}

      assert_raise Mix.Error, ~r/accept lists CVE-2026-1 for otp\/erts more than once/, fn ->
        AcceptList.parse!(accept([erts, erts]))
      end

      assert [%{package: "otp/erts"}, %{package: nil}] =
               AcceptList.parse!(accept([erts, Map.delete(erts, :package)]))
    end
  end

  describe "load!/1" do
    test "reads the list from mob.exs in the given directory", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mob.exs"), """
      import Config

      config :mob_dev,
        security_scan: [
          accept: [%{id: "CVE-2026-1", reason: "no distribution", until: ~D[2027-01-31]}]
        ]
      """)

      assert AcceptList.load!(dir) == [entry()]
    end

    test "an accept list in an imported file replaces the one in mob.exs", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mob.exs"), """
      import Config

      config :mob_dev,
        security_scan: [
          accept: [
            %{id: "CVE-2026-1", reason: "no distribution", until: ~D[2027-01-31]},
            %{id: "CVE-2026-2", reason: "no distribution", until: ~D[2027-01-31]}
          ]
        ]

      import_config "mob.local.exs"
      """)

      File.write!(Path.join(dir, "mob.local.exs"), """
      import Config

      config :mob_dev,
        security_scan: [
          accept: [%{id: "CVE-2026-3", reason: "local", until: ~D[2027-01-31]}]
        ]
      """)

      assert [%{id: "CVE-2026-3"}] = AcceptList.load!(dir)
    end

    test "a directory without mob.exs has no list", %{tmp_dir: dir} do
      assert AcceptList.load!(dir) == []
    end
  end

  describe "expired?/2" do
    test "an entry holds through its until date and expires the day after" do
      refute AcceptList.expired?(entry(%{until: @today}), @today)
      assert AcceptList.expired?(entry(%{until: Date.add(@today, -1)}), @today)
    end
  end

  describe "matches?/2" do
    test "matches on id; package narrows only when the entry names one" do
      assert AcceptList.matches?(entry(), finding())
      assert AcceptList.matches?(entry(%{package: "otp/erts"}), finding())
      refute AcceptList.matches?(entry(%{package: "otp/ssl"}), finding())
      refute AcceptList.matches?(entry(%{id: "CVE-2026-2"}), finding())
    end

    test "a finding without an id is never matched" do
      refute AcceptList.matches?(entry(), finding(id: nil))
    end
  end

  describe "annotate/3" do
    test "with no entries the report is returned unchanged" do
      r = report([finding()])
      assert AcceptList.annotate(r, [], @today) == r
    end

    test "marks a matching finding accepted, with the entry's reason and date" do
      other = finding(id: "CVE-2026-9", severity: :medium)
      annotated = AcceptList.annotate(report([finding(), other]), [entry()], @today)

      assert [accepted] = Report.accepted_findings(annotated)
      assert accepted.id == "CVE-2026-1"
      assert accepted.reason == "no distribution"
      assert accepted.until == ~D[2027-01-31]
      assert Report.open_findings(annotated) == [other]
    end

    test "an accepted finding no longer counts" do
      annotated = AcceptList.annotate(report([finding()]), [entry()], @today)

      assert Report.worst_severity(annotated) == :none
      assert Report.severity_counts(annotated).high == 0
    end

    test "an entry accepts every finding with its id, across packages" do
      findings = [finding(), finding(package: "otp/ssl")]
      annotated = AcceptList.annotate(report(findings), [entry()], @today)

      assert [%Finding{package: "otp/erts"}, %Finding{package: "otp/ssl"}] =
               Report.accepted_findings(annotated)
    end

    test "an entry with a package leaves the same id on another package open" do
      findings = [finding(), finding(package: "otp/ssl")]
      entries = [entry(%{package: "otp/erts"})]
      annotated = AcceptList.annotate(report(findings), entries, @today)

      assert [%Finding{package: "otp/ssl"}] = Report.open_findings(annotated)
    end

    test "an expired entry accepts nothing and is a high finding naming it" do
      entries = [entry(%{until: ~D[2026-12-11]})]
      annotated = AcceptList.annotate(report([finding()]), entries, @today)

      assert Report.accepted_findings(annotated) == []
      assert Report.severity_counts(annotated).high == 2

      assert [%Finding{} = expired] = accept_layer(annotated).findings
      assert expired.id == "MOB-ACCEPT-EXPIRED-CVE-2026-1"
      assert expired.severity == :high
      assert expired.layer == :accept_list
      assert expired.title =~ "expired on 2026-12-11"
      assert expired.title =~ "no distribution"
    end

    test "an expired entry is a finding even when its advisory is gone" do
      entries = [entry(%{until: ~D[2026-12-11]})]
      annotated = AcceptList.annotate(report([]), entries, @today)

      assert Report.worst_severity(annotated) == :high
    end

    test "an entry cannot accept the expiry finding of another entry" do
      entries = [
        entry(%{until: ~D[2026-12-11]}),
        entry(%{id: "MOB-ACCEPT-EXPIRED-CVE-2026-1"})
      ]

      annotated = AcceptList.annotate(report([]), entries, @today)

      assert Report.accepted_findings(annotated) == []
      assert Report.worst_severity(annotated) == :high
    end

    test "an entry that matches no finding is a ⚠ note, not a finding" do
      entries = [entry(%{id: "CVE-2026-404", package: "openssl"})]
      annotated = AcceptList.annotate(report([finding()]), entries, @today)
      layer = accept_layer(annotated)

      assert layer.findings == []
      assert Report.severity_counts(annotated).high == 1

      assert Enum.any?(layer.notes, fn note ->
               String.contains?(note, "⚠") and
                 String.contains?(note, "CVE-2026-404 for openssl") and
                 String.contains?(note, "matches no finding")
             end)
    end

    test "a matched entry gets no ⚠ note, and the layer says how many were accepted" do
      annotated = AcceptList.annotate(report([finding()]), [entry()], @today)
      layer = accept_layer(annotated)

      refute Enum.any?(layer.notes, &String.contains?(&1, "⚠"))
      assert Enum.any?(layer.notes, &String.contains?(&1, "1 finding(s) accepted"))
    end

    test "the accept_list layer comes after the scan's own layers" do
      annotated = AcceptList.annotate(report([finding()]), [entry()], @today)

      assert Enum.map(annotated.layers, & &1.name) == [:bundled_runtime, :accept_list]
    end
  end

  describe "Report.maybe_exit_strict/2 on an annotated report" do
    test "passes when every blocking finding is accepted" do
      annotated = AcceptList.annotate(report([finding()]), [entry()], @today)

      assert Report.maybe_exit_strict(annotated, true) == :ok
    end

    test "exits 1 on an expired entry, even when its advisory is gone" do
      annotated = AcceptList.annotate(report([]), [entry(%{until: ~D[2026-12-11]})], @today)

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert catch_exit(Report.maybe_exit_strict(annotated, true)) == {:shutdown, 1}
      end)
    end
  end
end
