defmodule MobDev.ReleaseAndroid do
  @moduledoc """
  Builds the signed release AAB for a Mob Android app.

  Called by `mix mob.release --android`. The pipeline:

    1. Regenerate the `mob.exs` `url_schemes` intent filter and
       `orientations` in `AndroidManifest.xml` (`MobDev.UrlSchemes`,
       `MobDev.AppOrientation`), so the release doesn't depend on a dev build
       having stamped the current settings.
    2. Regenerate the plugin-derived files (runtime manifest, driver tables,
       migrations, images) and run the same native build as
       `mix mob.deploy --native` (`MobDev.NativeBuild.build_android_native/2`)
       for every Gradle `abiFilters` ABI: `jniLibs/<abi>/lib<app>.so` is
       rebuilt with the current plugins linked in, never reused from the last
       deploy (MOB-404). No device needed.
    3. Copy the arm64 OTP tree to a temp staging dir and add:
       - App + dep BEAMs (flattened into `{app_name}/`)
       - App `priv/` → `{app_name}/priv/`
       - exqlite BEAMs → `lib/exqlite-{vsn}/ebin/` (OTP lib structure needed
         for `:code.lib_dir(:exqlite)` to resolve correctly at runtime),
         after removing the runtime's own `lib/exqlite-*`
    4. Run `MobDev.OtpAssetBundle.build/3` — strips unused OTP libs (never
       one the app's runtime dependency closure needs, see
       `MobDev.OtpRequiredApps`, plus mob.exs's
       `android_strip_extra_prefixes`), build-time files, AppleDouble files
       and optional BEAM chunks, then zips the tree to
       `src/release/assets/otp.zip`.
    5. Run `./gradlew bundleRelease` — signs the AAB using the keystore
       configured in `android/keystore.properties`.

  `MobBridge.extractOtpIfNeeded()` (Kotlin) extracts `otp.zip` into
  `<filesDir>/otp/` on first launch. Without this zip the app crashes
  immediately — the BEAM has no runtime or application BEAMs to load.

  The zip is written to the `release`-variant asset source set, not the
  shared `main` one — Gradle only merges `src/release/assets/` into release
  builds, so a leftover zip from a prior release build can never leak into
  (and silently poison) a subsequent debug build. See
  `decisions/2026-07-24-release-otp-zip-variant-scoped-assets.md`.
  """

  @app_assets "android/app/src/release/assets"

  @doc false
  @spec otp_zip_path() :: String.t()
  def otp_zip_path, do: Path.expand(Path.join(@app_assets, "otp.zip"))

  @doc """
  Runs the full Android release pipeline and returns `{:ok, aab_path}` or
  `{:error, reason}`.
  """
  @spec build_aab(keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def build_aab(opts \\ []) do
    app_name = Mix.Project.config()[:app] |> to_string()
    slim = Keyword.get(opts, :slim, true)

    with :ok <- check_android_project(),
         cfg = MobDev.NativeBuild.__load_config__(),
         :ok <- MobDev.MobDirCheck.check!(cfg[:mob_dir]),
         :ok <- MobDev.NativeBuild.apply_android_url_schemes!(cfg),
         :ok <- MobDev.NativeBuild.apply_android_orientation!(cfg),
         :ok <- MobDev.NativeBuild.prepare_plugin_build_state!(target: :android_release),
         {:ok, abis} <- MobDev.NativeBuild.release_android_abis(),
         log("Building native library for #{Enum.join(abis, ", ")}..."),
         {:ok, otp} <- MobDev.NativeBuild.build_android_native(cfg, abis: abis),
         {:ok, otp_arm64} <- release_otp(otp),
         {:ok, info} <- stage_and_zip(otp_arm64, app_name, slim, cfg),
         log_kept_required(info.kept_required),
         log(
           "  #{info.zipped_files} files, " <>
             "#{div(info.original_size_kb, 1024)}MB → #{div(info.zip_size_kb, 1024)}MB"
         ),
         log("Running ./gradlew bundleRelease..."),
         {:ok, aab} <- gradle_bundle_release() do
      {:ok, aab}
    end
  end

  # otp.zip ships the arm64 OTP tree (BEAMs are ABI-independent; each ABI's
  # ERTS helpers ride in jniLibs). Reuse the native build's copy.
  defp release_otp(%{"arm64-v8a" => dir}), do: {:ok, dir}
  defp release_otp(_otp), do: MobDev.OtpDownloader.ensure_android("arm64-v8a")

  # ── Staging ──────────────────────────────────────────────────────────────────

  @doc false
  # The staging copy (OTP runtime + app) is removed however this ends:
  # success, an error from either step, or a raise. `tmp_dir` is where the
  # staging copy is made. Public for testing.
  @spec stage_and_zip(Path.t(), String.t(), boolean(), keyword(), Path.t()) ::
          {:ok, map()} | {:error, term()}
  def stage_and_zip(otp_dir, app_name, slim, cfg, tmp_dir \\ System.tmp_dir!()) do
    staging = Path.join(tmp_dir, "mob_android_release_#{:erlang.unique_integer([:positive])}")

    try do
      exclude =
        if Keyword.has_key?(cfg, :exclude_optional_apps),
          do: MobDev.HotPush.parse_exclude_optional_apps(cfg),
          else: MobDev.HotPush.exclude_optional_apps()

      runtime_opts = [target: :android_release, exclude_optional_apps: exclude]

      runtime_libs =
        runtime_opts
        |> MobDev.HotPush.runtime_lib_names()
        |> keep_nx_eigen_companion()

      cfg = Keyword.put(cfg, :exclude_optional_apps, exclude)

      log("Staging OTP tree + app BEAMs...")

      with :ok <- stage_otp_tree(otp_dir, staging, app_name, runtime_libs, runtime_opts) do
        log("Building otp.zip (stripping unused OTP libs)...")
        build_zip(staging, otp_zip_path(), slim, cfg, runtime_libs)
      end
    after
      File.rm_rf(staging)
    end
  end

  defp stage_otp_tree(otp_dir, staging, app_name, runtime_libs, runtime_opts) do
    File.rm_rf!(staging)

    case System.cmd("cp", ["-R", otp_dir <> "/.", staging], stderr_to_stdout: true) do
      {_, 0} ->
        add_app_beams!(staging, app_name, runtime_opts)
        add_app_priv!(staging, app_name)
        add_exqlite!(staging, runtime_libs)

        :ok

      {out, _} ->
        {:error, "Failed to copy OTP tree: #{out}"}
    end
  end

  # Flatten all runtime BEAMs (app + deps) into {staging}/{app_name}/.
  # This mirrors how the deployer stages BEAMs for adb push:
  # all dirs are copied into one flat directory on the -pa code path.
  #
  # Then the app config (MobDev.AppConfig) is baked for a release (Insider
  # forced to production, so it refuses the build) straight into the staging
  # copy, over the dev one the app's ebin carried: written into `_build`, a
  # concurrent `mix mob.watch` could swap the dev config back in before the
  # copy.
  defp add_app_beams!(staging, app_name, runtime_opts) do
    beam_dirs = collect_beam_dirs(runtime_opts)
    dest = Path.join(staging, app_name)
    File.mkdir_p!(dest)

    Enum.each(beam_dirs, fn dir ->
      System.cmd("cp", ["-r", "#{Path.expand(dir)}/.", dest], stderr_to_stdout: true)
    end)

    MobDev.AppConfig.write!(dest, release: true)
  end

  defp add_app_priv!(staging, app_name) do
    local_priv = Path.join(File.cwd!(), "priv")

    if File.dir?(local_priv) do
      dest = Path.join([staging, app_name, "priv"])
      File.rm_rf!(dest)
      System.cmd("cp", ["-R", local_priv, dest], stderr_to_stdout: true)
    end

    :ok
  end

  @doc false
  # exqlite BEAMs must live at lib/exqlite-VSN/ebin/ in the OTP root so that
  # :code.lib_dir(:exqlite) resolves correctly. mob_beam.c creates the
  # sqlite3_nif.so symlink at runtime from the APK's nativeLibraryDir.
  # Reads exqlite from the current Mix env's build path. Public for testing.
  @spec add_exqlite!(Path.t(), MapSet.t(String.t())) :: :ok
  def add_exqlite!(
        staging,
        runtime_libs \\ MobDev.HotPush.runtime_lib_names(target: :android_release)
      ) do
    case exqlite_ebin!(runtime_libs, Mix.Project.build_path()) do
      :none ->
        :ok

      {:ok, vsn, ebin} ->
        prune_otp_lib!(staging, "exqlite")
        lib_dir = Path.join(staging, "lib/exqlite-#{vsn}")
        File.mkdir_p!(Path.join(lib_dir, "ebin"))
        File.mkdir_p!(Path.join(lib_dir, "priv"))

        System.cmd("cp", ["-r", "#{Path.expand(ebin)}/.", Path.join(lib_dir, "ebin")],
          stderr_to_stdout: true
        )

        :ok
    end
  end

  @doc false
  # Where the exqlite BEAMs to stage are: `:none` when exqlite is not among
  # the libs the app ships (a stale mix.lock entry does not count), else its
  # ebin under the current Mix env's build path. Raises when the app ships
  # exqlite but it is not compiled there, instead of producing a release
  # without SQLite (it used to read `_build/dev`, which a `MIX_ENV=prod`
  # release never compiles). Public for testing.
  @spec exqlite_ebin!(MapSet.t(String.t()), Path.t()) :: :none | {:ok, String.t(), Path.t()}
  def exqlite_ebin!(runtime_libs, build_path) do
    ebin = Path.join([build_path, "lib", "exqlite", "ebin"])
    app_file = Path.join(ebin, "exqlite.app")

    cond do
      not MapSet.member?(runtime_libs, "exqlite") ->
        :none

      vsn = MobDev.AppFile.vsn_from_path(app_file) ->
        {:ok, vsn, ebin}

      true ->
        Mix.raise(
          "exqlite is a runtime dependency but #{app_file} was not found. " <>
            "Run `mix compile` in this Mix env (MIX_ENV=#{Mix.env()}) before the release."
        )
    end
  end

  @doc false
  # Removes every non-OTP, non-Elixir `lib/<app>-*` entry in `staging` that is
  # outside the release's runtime closure. The Android native build stages deps
  # (`pythonx`, `nx_eigen`, `fine`) directly into the shared cached OTP tree,
  # and the tarball ships its own `exqlite-*`: entries left over from another
  # project, a removed dep, or an optional dep excluded via
  # `exclude_optional_apps` must not survive into `otp.zip` (or pull in OTP
  # libs like `inets`), whether or not the current Mix build dir has compiled
  # them. OTP and Elixir's own bundled libraries are untouched here and left to
  # `OtpAssetBundle`. Public for testing.
  @spec prune_staged_apps!(Path.t(), MapSet.t(String.t()), [String.t()]) :: :ok
  def prune_staged_apps!(staging, runtime_libs, exclude \\ []) do
    bundled = MobDev.OtpAudit.bundled_runtime_libs()
    kept = staged_runtime_closure(staging, runtime_libs, exclude)
    prune_staged_apps_to_closure!(staging, kept, exclude, bundled)
  end

  defp prune_staged_apps_to_closure!(staging, kept, exclude, bundled) do
    lib_dir = Path.join(staging, "lib")

    case File.ls(lib_dir) do
      {:ok, entries} ->
        for entry <- entries,
            entry_path = Path.join(lib_dir, entry),
            File.dir?(entry_path),
            app = staged_lib_name(entry_path, entry),
            not MapSet.member?(kept, app),
            not MapSet.member?(bundled, app) or app in exclude do
          File.rm_rf!(entry_path)
        end

        :ok

      {:error, _} ->
        :ok
    end
  end

  defp staged_runtime_closure(staging, runtime_libs, exclude) do
    bundled = MobDev.OtpAudit.bundled_runtime_libs()

    available_optional =
      runtime_libs
      |> MapSet.union(bundled)
      |> keep_nx_eigen_companion()

    MobDev.OtpRequiredApps.closure(staging, keep_nx_eigen_companion(runtime_libs),
      exclude_optional_apps: exclude,
      available_optional_apps: available_optional
    )
  end

  # `NativeBuild.install_nx_eigen_otp_lib/2` stages `fine` alongside `nx_eigen`
  # so `:code.priv_dir(:fine)` resolves, even though `fine` is `runtime: false`
  # and absent from `nx_eigen.app`.
  defp keep_nx_eigen_companion(set) do
    if MapSet.member?(set, "nx_eigen"),
      do: MapSet.put(set, "fine"),
      else: set
  end

  defp staged_lib_name(entry_path, entry) do
    case Path.wildcard(Path.join([entry_path, "ebin", "*.app"])) do
      [app_file | _] ->
        case :file.consult(String.to_charlist(app_file)) do
          {:ok, [{:application, name, _props}]} -> to_string(name)
          _ -> strip_lib_vsn(entry)
        end

      [] ->
        strip_lib_vsn(entry)
    end
  end

  defp strip_lib_vsn(entry) do
    Regex.replace(Regex.compile!("-[0-9].*$"), entry, "")
  end

  @doc false
  # Removes every `lib/<name>-*` of the staging tree. The cached OTP runtime
  # carries its own exqlite (0.36.0 when this was written), which shipped next
  # to the app's: two `lib/exqlite-*` on the code path, and which one loads
  # left to chance. `mix mob.deploy` prunes the same way on the device
  # (`prune_other_versions_cmd`). Public for testing.
  @spec prune_otp_lib!(Path.t(), String.t()) :: :ok
  def prune_otp_lib!(staging, name) do
    staging
    |> Path.join("lib/#{name}-*")
    |> Path.wildcard()
    |> Enum.each(&File.rm_rf!/1)
  end

  # Same runtime BEAM collection as deployer.collect_beam_dirs/0: app + deps +
  # eex (Elixir stdlib, not in _build/). No host OTP apps: the runtime ships
  # ssl, and a host copy here shadowed it in every release (MOB-493).
  defp collect_beam_dirs(runtime_opts) do
    app_dirs = MobDev.HotPush.runtime_beam_dirs(runtime_opts)

    eex_ebin = Path.join(to_string(:code.lib_dir(:eex)), "ebin")
    eex = if File.dir?(eex_ebin), do: [eex_ebin], else: []

    app_dirs ++ eex
  end

  # ── otp.zip ──────────────────────────────────────────────────────────────────

  @doc false
  # `config :mob_dev, android_strip_extra_prefixes: [...]` in mob.exs: OTP libs
  # this app never starts, dropped on top of OtpAssetBundle's default list.
  # Explicit, so they are dropped even if the app's closure lists one. Public
  # for testing.
  @spec build_zip(Path.t(), Path.t(), boolean(), keyword(), MapSet.t(String.t())) ::
          {:ok, map()} | {:error, term()}
  def build_zip(staging, zip_path, slim, cfg, runtime_libs) do
    extra_prefixes = strip_extra_prefixes!(cfg[:android_strip_extra_prefixes])
    exclude = MobDev.HotPush.parse_exclude_optional_apps(cfg)
    bundled = MobDev.OtpAudit.bundled_runtime_libs()
    required = staged_runtime_closure(staging, runtime_libs, exclude)

    prune_staged_apps_to_closure!(staging, required, exclude, bundled)

    MobDev.OtpAssetBundle.build(staging, zip_path,
      slim: slim,
      required_closure: required,
      strip_extra_prefixes: extra_prefixes
    )
  end

  @doc false
  # mob.exs's `android_strip_extra_prefixes`: a list of OTP application names
  # (atoms or strings), `[]` when unset. Raises on anything else. Public for
  # testing.
  @spec strip_extra_prefixes!(term()) :: [atom() | String.t()]
  def strip_extra_prefixes!(nil), do: []

  def strip_extra_prefixes!(names) when is_list(names) do
    if Enum.all?(names, &(is_atom(&1) or is_binary(&1))),
      do: names,
      else: bad_strip_extra_prefixes!(names)
  end

  def strip_extra_prefixes!(other), do: bad_strip_extra_prefixes!(other)

  defp bad_strip_extra_prefixes!(value) do
    Mix.raise(
      "mob.exs: android_strip_extra_prefixes must be a list of OTP application names, got: " <>
        inspect(value)
    )
  end

  defp log_kept_required([]), do: :ok

  defp log_kept_required(libs),
    do: log("  kept OTP libs the app needs (not slimmed): #{Enum.join(libs, ", ")}")

  # ── Gradle ───────────────────────────────────────────────────────────────────

  defp gradle_bundle_release do
    gradlew = Path.expand("android/gradlew")
    aab = Path.expand("android/app/build/outputs/bundle/release/app-release.aab")

    case System.cmd("bash", [gradlew, "bundleRelease", "--no-daemon"],
           cd: Path.expand("android"),
           stderr_to_stdout: true,
           into: IO.stream()
         ) do
      {_, 0} ->
        if File.exists?(aab) do
          {:ok, aab}
        else
          {:error, "Gradle succeeded but AAB not found at #{aab}"}
        end

      {_, rc} ->
        {:error, "Gradle bundleRelease failed (exit #{rc}) — see output above."}
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────────

  defp check_android_project do
    cond do
      not File.dir?("android") ->
        {:error, "No android/ directory — run from the root of a Mob Android project."}

      not File.exists?("android/gradlew") ->
        {:error, "android/gradlew not found."}

      true ->
        :ok
    end
  end

  defp log(msg), do: Mix.shell().info("  #{msg}")
end
