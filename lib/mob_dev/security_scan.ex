defmodule MobDev.SecurityScan do
  @moduledoc """
  Top-level API for `mix mob.security_scan`.

  Runs every layer of the scan against the current project and
  returns a `Report`. Layers cover:

    * Hex dependency CVEs (`mix_audit` + OSV)
    * Android Gradle dependency CVEs (`osv-scanner`)
    * iOS Swift Package dependency CVEs (`osv-scanner`)
    * Bundled-runtime CVEs — OpenSSL/SQLite/OTP/Elixir baked into
      the OTP tarballs (manifest + fingerprint verification,
      erlang/otp GitHub advisories, OpenSSL vulnerability pages and
      branch end-of-life)
    * C source static analysis (semgrep, flawfinder)
    * Kotlin static analysis (detekt)
    * Swift static analysis (`xcodebuild analyze`)

  Each layer can be disabled with `--skip <name>`. Layers
  never raise: a missing tool or unreadable file lands as a
  `LayerResult` with status `:tool_missing` or `:error`, not
  an exception.

  The project's accept list (`mob.exs`, `security_scan: [accept: …]`) is
  then applied to the report: see `MobDev.SecurityScan.AcceptList`. An
  invalid list raises `Mix.Error` before any layer runs.
  """

  alias MobDev.SecurityScan.{AcceptList, Report, Runner}

  @default_layers [
    MobDev.SecurityScan.Layers.HexDeps,
    MobDev.SecurityScan.Layers.GradleDeps,
    MobDev.SecurityScan.Layers.SwiftDeps,
    MobDev.SecurityScan.Layers.BundledRuntime,
    MobDev.SecurityScan.Layers.CSource,
    MobDev.SecurityScan.Layers.KotlinSource,
    MobDev.SecurityScan.Layers.SwiftSource
  ]

  @doc """
  Run the scan. `opts` may include:

    * `:layers` — module list, defaults to `default_layers/0`
    * `:skip` — list of layer-name atoms to skip
    * `:project_root` — directory to scan; defaults to `File.cwd!/0`
    * `:on_layer_start` / `:on_layer_done` — progress callbacks
    * `:mob_config` — a loaded `mob.exs` `:mob_dev` config to take the
      accept list from, instead of reading `mob.exs` in `:project_root`.
      The bundled-runtime layer reads its strip settings from the same
      option
    * `:today` — the date accept-list entries expire against; defaults to
      `Date.utc_today/0`
  """
  @spec run(keyword()) :: Report.t()
  def run(opts \\ []) do
    layers = Keyword.get(opts, :layers, default_layers())
    accept = accept_list(opts)
    today = Keyword.get(opts, :today, Date.utc_today())

    layers
    |> Runner.run(opts)
    |> AcceptList.annotate(accept, today)
  end

  defp accept_list(opts) do
    case Keyword.fetch(opts, :mob_config) do
      {:ok, mob_config} -> AcceptList.parse!(mob_config)
      :error -> AcceptList.load!(Keyword.get(opts, :project_root, File.cwd!()))
    end
  end

  @doc "Default layer list. New layers register here as they are built."
  @spec default_layers() :: [module()]
  def default_layers, do: @default_layers
end
