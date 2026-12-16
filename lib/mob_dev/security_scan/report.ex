defmodule MobDev.SecurityScan.Report do
  @moduledoc """
  Aggregate result of a security scan: every layer's `LayerResult`
  plus run metadata. The report is the single object handed to
  formatters (terminal, JSON, markdown) and the value returned
  from `MobDev.SecurityScan.run/1`.

  Severity rollup helpers (`severity_counts/1`, `worst_severity/1`)
  are colocated here so formatters and the `--strict` exit-code
  logic agree on the math. They count open findings only: a finding the
  project's accept list covers (`MobDev.SecurityScan.AcceptList`) stays in
  the report and never counts.
  """

  alias MobDev.SecurityScan.{Finding, LayerResult}

  @type t :: %__MODULE__{
          started_at: DateTime.t(),
          finished_at: DateTime.t() | nil,
          project_root: String.t(),
          layers: [LayerResult.t()]
        }

  @derive Jason.Encoder
  defstruct started_at: nil,
            finished_at: nil,
            project_root: nil,
            layers: []

  @doc "Flatten findings across all layers, accepted ones included."
  @spec all_findings(t()) :: [Finding.t()]
  def all_findings(%__MODULE__{layers: layers}) do
    Enum.flat_map(layers, & &1.findings)
  end

  @doc "The findings that count: every finding the accept list does not cover."
  @spec open_findings(t()) :: [Finding.t()]
  def open_findings(%__MODULE__{} = report) do
    report |> all_findings() |> Enum.reject(& &1.accepted)
  end

  @doc "The findings the accept list covers, with their `reason` and `until`."
  @spec accepted_findings(t()) :: [Finding.t()]
  def accepted_findings(%__MODULE__{} = report) do
    report |> all_findings() |> Enum.filter(& &1.accepted)
  end

  @doc """
  Count open findings by severity across the report.
  Returns a map keyed by `:critical`, `:high`, `:medium`, `:low`,
  `:unknown` — every key is present (zero if no findings at that level).
  Accepted findings are not counted.
  """
  @spec severity_counts(t()) :: %{Finding.severity() => non_neg_integer()}
  def severity_counts(%__MODULE__{} = report) do
    base = %{critical: 0, high: 0, medium: 0, low: 0, unknown: 0}

    report
    |> open_findings()
    |> Enum.reduce(base, fn %Finding{severity: sev}, acc ->
      Map.update(acc, sev, 1, &(&1 + 1))
    end)
  end

  @doc """
  Worst severity among the open findings. Returns `:none` when the
  report has none (accepted findings do not count).
  """
  @spec worst_severity(t()) :: Finding.severity() | :none
  def worst_severity(%__MODULE__{} = report) do
    counts = severity_counts(report)

    cond do
      counts.critical > 0 -> :critical
      counts.high > 0 -> :high
      counts.medium > 0 -> :medium
      counts.low > 0 -> :low
      counts.unknown > 0 -> :unknown
      true -> :none
    end
  end

  @doc "Total wall-clock duration of the scan in milliseconds, or nil if not yet finished."
  @spec duration_ms(t()) :: non_neg_integer() | nil
  def duration_ms(%__MODULE__{started_at: nil}), do: nil
  def duration_ms(%__MODULE__{finished_at: nil}), do: nil

  def duration_ms(%__MODULE__{started_at: s, finished_at: f}) do
    DateTime.diff(f, s, :millisecond)
  end

  @doc """
  If `strict?` is true and the report contains medium-or-worse findings,
  print a message to stderr and `exit({:shutdown, 1})`. Otherwise returns
  `:ok`. Shared between `mix mob.security_scan` and its `.log` sibling.
  """
  @spec maybe_exit_strict(t(), boolean() | nil) :: :ok
  def maybe_exit_strict(_report, nil), do: :ok
  def maybe_exit_strict(_report, false), do: :ok

  def maybe_exit_strict(report, true) do
    case worst_severity(report) do
      sev when sev in [:critical, :high, :medium] ->
        Mix.shell().error("--strict: #{sev} finding(s) present")
        exit({:shutdown, 1})

      _ ->
        :ok
    end
  end
end
