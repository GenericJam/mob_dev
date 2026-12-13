defmodule MobDev.SecurityScan.AcceptList do
  @moduledoc """
  The accept list of `mix mob.security_scan`: findings a project has looked
  at and decided do not apply to it, each with a reason and an expiry date.

      # mob.exs
      config :mob_dev,
        security_scan: [
          accept: [
            %{
              id: "CVE-2026-12345",
              reason: "no Erlang distribution in a release",
              until: ~D[2027-01-31]
            }
          ]
        ]

  An entry matches every finding with that `id`; an optional `package:`
  narrows it to one package. For an advisory that is one finding. For the
  static-analysis layers the id is the rule (`flawfinder/strcpy`) and the
  package the file, so an entry accepts every hit of the rule, later ones
  included. A matched finding is marked `accepted` and
  carries the entry's `reason` and `until`: it stays in the report and no
  longer counts (`Report.severity_counts/1`), so `--strict` and
  `mix mob.release --security-gate` pass on it.

  The list is reported as a layer of its own, `:accept_list`:

    * an entry whose `until` has passed accepts nothing and is a `:high`
      finding, whether or not the advisory is still reported. Renewing or
      removing the entry is the only way past it;
    * an entry that matches no finding is a `⚠` note, not a finding: a
      partial scan (a layer whose tool is missing, a machine that caches
      only one platform's runtime) would otherwise fail on entries that are
      still needed elsewhere.

  See `decisions/2026-12-12-scan-accept-list.md`.
  """

  alias MobDev.SecurityScan.{Finding, LayerResult, Report}

  @layer :accept_list
  @required [:id, :reason, :until]
  @optional [:package]
  @scan_options [:accept]

  @typedoc "One validated accept-list entry."
  @type entry :: %{
          id: String.t(),
          reason: String.t(),
          until: Date.t(),
          package: String.t() | nil
        }

  @doc """
  The accept list of the project at `project_root`, read from its `mob.exs`
  (and what it imports, such as `mob.local.exs`). `[]` when there is no
  `mob.exs` or no list. Raises `Mix.Error` on an invalid list.

  `Config` merges keyword lists, not lists of maps: an `accept:` in an
  imported file replaces the one before it, it does not add to it.
  """
  @spec load!(Path.t()) :: [entry()]
  def load!(project_root) do
    project_root |> MobDev.Config.load_mob_config() |> parse!()
  end

  @doc """
  Validates the accept list in a loaded `mob.exs` `:mob_dev` config and
  returns its entries. Raises `Mix.Error` naming the entry and what is wrong
  with it: a list that cannot be read must not be mistaken for an empty one.
  """
  @spec parse!(keyword()) :: [entry()]
  def parse!(mob_config) do
    scan_config = scan_config!(mob_config[:security_scan])

    case Keyword.get(scan_config, :accept, []) do
      entries when is_list(entries) ->
        entries
        |> Enum.with_index(1)
        |> Enum.map(&entry!/1)
        |> reject_duplicates!()

      other ->
        invalid!("accept must be a list of maps, got: #{inspect(other)}")
    end
  end

  @doc """
  Applies `entries` to `report` as of `today`: marks the findings they
  accept and appends the `:accept_list` layer (expired entries as `:high`
  findings, unmatched ones as `⚠` notes). With no entries the report is
  returned unchanged.
  """
  @spec annotate(Report.t(), [entry()], Date.t()) :: Report.t()
  def annotate(%Report{} = report, [], %Date{}), do: report

  def annotate(%Report{} = report, entries, %Date{} = today) do
    {expired, active} = Enum.split_with(entries, &expired?(&1, today))
    findings = Report.all_findings(report)
    unmatched = Enum.reject(active, fn entry -> Enum.any?(findings, &matches?(entry, &1)) end)
    layers = Enum.map(report.layers, &accept_findings(&1, active))
    accepted = layers |> Enum.flat_map(& &1.findings) |> Enum.count(& &1.accepted)

    %{report | layers: layers ++ [layer_result(entries, accepted, expired, unmatched)]}
  end

  @doc "Whether `entry` no longer holds on `today`. It holds through its `until` date."
  @spec expired?(entry(), Date.t()) :: boolean()
  def expired?(%{until: until}, %Date{} = today), do: Date.compare(today, until) == :gt

  @doc """
  Whether `entry` covers `finding`: same advisory id and, when the entry
  names a package, same package. A finding without an id is never covered.
  """
  @spec matches?(entry(), Finding.t()) :: boolean()
  def matches?(%{id: id, package: package}, %Finding{} = finding) do
    finding.id == id and (is_nil(package) or finding.package == package)
  end

  defp accept_findings(%LayerResult{} = layer, active) do
    %{layer | findings: Enum.map(layer.findings, &accept_finding(&1, active))}
  end

  defp accept_finding(%Finding{} = finding, active) do
    case Enum.find(active, &matches?(&1, finding)) do
      nil -> finding
      entry -> %{finding | accepted: true, reason: entry.reason, until: entry.until}
    end
  end

  defp layer_result(entries, accepted, expired, unmatched) do
    %LayerResult{
      name: @layer,
      status: :ok,
      findings: Enum.map(expired, &expired_finding/1),
      notes: [
        "#{length(entries)} accept-list entries in mob.exs, #{accepted} finding(s) accepted"
        | Enum.map(unmatched, &unmatched_note/1)
      ]
    }
  end

  defp expired_finding(entry) do
    %Finding{
      id: "MOB-ACCEPT-EXPIRED-#{entry.id}",
      severity: :high,
      package: entry.package,
      title:
        "Accept-list entry for #{entry.id} expired on #{entry.until} " <>
          "(#{entry.reason}): renew or remove it in mob.exs",
      source: @layer,
      layer: @layer
    }
  end

  defp unmatched_note(entry) do
    "⚠ accept-list entry #{label(entry)} (until #{entry.until}) matches no finding of this scan: " <>
      "remove it once the advisory is fixed (a layer that did not run can also explain it)"
  end

  defp label(%{id: id, package: nil}), do: id
  defp label(%{id: id, package: package}), do: "#{id} for #{package}"

  defp scan_config!(nil), do: []

  defp scan_config!(config) do
    if not Keyword.keyword?(config) do
      invalid!("security_scan must be a keyword list, got: #{inspect(config)}")
    end

    keys = Keyword.keys(config)

    case {Enum.uniq(keys) -- @scan_options, keys -- Enum.uniq(keys)} do
      {[], []} -> config
      {[], twice} -> invalid!("option(s) given more than once: #{inspect(Enum.uniq(twice))}")
      {unknown, _} -> invalid!("unknown security_scan option(s): #{inspect(unknown)}")
    end
  end

  defp entry!({%{} = raw, index}) when not is_struct(raw) do
    case Map.keys(raw) -- (@required ++ @optional) do
      [] -> :ok
      unknown -> invalid_entry!(index, raw, "unknown key(s) #{inspect(unknown)}")
    end

    %{
      id: text!(raw, :id, index),
      reason: text!(raw, :reason, index),
      until: until!(raw, index),
      package: package!(raw, index)
    }
  end

  defp entry!({raw, index}) do
    invalid_entry!(index, raw, "must be a map with id, reason and until")
  end

  defp text!(raw, key, index) do
    case raw[key] do
      value when is_binary(value) ->
        cond do
          String.trim(value) == "" -> invalid_entry!(index, raw, "#{key} must not be empty")
          value =~ "\n" -> invalid_entry!(index, raw, "#{key} must be a single line")
          true -> value
        end

      nil ->
        invalid_entry!(index, raw, "#{key} is required")

      _other ->
        invalid_entry!(index, raw, "#{key} must be a string")
    end
  end

  defp until!(raw, index) do
    case raw[:until] do
      %Date{} = date -> date
      nil -> invalid_entry!(index, raw, "until is required")
      _other -> invalid_entry!(index, raw, "until must be a date, such as ~D[2027-01-31]")
    end
  end

  defp package!(raw, index) do
    if is_nil(raw[:package]), do: nil, else: text!(raw, :package, index)
  end

  defp reject_duplicates!(entries) do
    case entries |> Enum.map(&label/1) |> Enum.frequencies() |> Enum.filter(&(elem(&1, 1) > 1)) do
      [] -> entries
      [{label, _count} | _] -> invalid!("accept lists #{label} more than once")
    end
  end

  @spec invalid_entry!(pos_integer(), term(), String.t()) :: no_return()
  defp invalid_entry!(index, raw, message) do
    invalid!("accept entry #{index} (#{inspect(raw)}): #{message}")
  end

  @spec invalid!(String.t()) :: no_return()
  defp invalid!(message), do: Mix.raise("mob.exs: security_scan: #{message}")
end
