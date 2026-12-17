defmodule MobDev.Release do
  @moduledoc """
  Build a signed, App-Store-ready iOS `.ipa` for the current Mob project.

  Mirrors `MobDev.NativeBuild`'s physical-device build pipeline but signs
  with a distribution identity, embeds an App Store provisioning profile,
  drops EPMD + the distribution-related BEAM args (the `MOB_RELEASE` flag),
  and packages the `.app` as a `.ipa` instead of installing it.

  Output path: `_build/mob_release/<App>.ipa`.

  ## Required mob.exs keys

      config :mob_dev,
        bundle_id:                "com.example.app",
        ios_team_id:              "ABC123XYZ4",
        # Distribution-only — falls back to auto-detect if absent:
        ios_dist_sign_identity:   "Apple Distribution: Your Name (ABC123XYZ4)",
        ios_dist_profile_uuid:    "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"

  Auto-detection looks for `Apple Distribution: ...` certificates in the
  keychain and picks the first matching App Store provisioning profile
  (one with no `ProvisionedDevices` and no `ProvisionsAllDevices`).

  ## Optional keys

      config :mob_dev,
        # Ship mob's public-API `screenshot` NIF in the release build (default: false).
        # Normally the whole iOS test harness is stripped from release because its
        # synthetic-input NIFs use private selectors the App Store rejects; `screenshot`
        # uses only public APIs, so this opts just it back in — letting an agent SEE a
        # shipped app's screen to error-correct. It captures the app's own window with no
        # OS prompt/indicator, so enabling it is a deliberate choice. tap/type stay stripped.
        ios_release_screenshot: true
  """

  @doc """
  Build a signed `.ipa` for App Store / TestFlight distribution.

  Returns `{:ok, ipa_path}` or `{:error, reason}`.
  """
  @spec build_ipa(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def build_ipa(opts \\ []) do
    cfg = MobDev.NativeBuild.__load_config__()
    MobDev.MobDirCheck.check!(cfg[:mob_dir])
    slim = Keyword.get(opts, :slim, true)
    project_swift_sources = MobDev.NativeBuild.project_swift_sources(cfg)

    activated = MobDev.Plugin.activated()
    MobDev.Plugin.Validator.raise_on_cross_plugin_conflicts!(activated)

    # Before signing resolution, the OTP download and the script/bootstrap
    # writes, so a plugin the gate refuses leaves nothing built or downloaded.
    inputs_dir = MobDev.NativeBuild.ios_build_inputs_dir(:ios_device)
    plugin_env = plugin_release_env(activated, Path.expand("ios/build_device.zig"), inputs_dir)

    with :ok <- check_macos(),
         :ok <- check_xcrun(),
         # The SDK the script's `xcrun -sdk iphoneos` compiles against.
         {:ok, sdk_version} <- MobDev.Toolchain.ios_sdk_version("iphoneos"),
         # The plugin-derived files a dev build regenerates (driver_tab_ios.c,
         # the runtime manifest, ...), so the release never links or bundles
         # the plugin set of the last dev build (MOB-404).
         :ok <- MobDev.NativeBuild.prepare_plugin_build_state!(target: :ios_release),
         :ok <- check_driver_table(),
         :ok <- check_ios_info_plist(),
         {:ok, cfg} <- resolve_distribution_signing(cfg),
         {:ok, otp_root} <- MobDev.OtpDownloader.ensure_ios_device(),
         {:ok, plugin_archives} <-
           MobDev.NativeBuild.build_plugin_static_archives(:ios_device, :ios, otp_root,
             mob_dir: Path.expand(cfg[:mob_dir])
           ),
         {:ok, project_nifs} <- MobDev.NativeBuild.project_nif_build_inputs(:ios_device) do
      script_path = "ios/release_device.sh"
      File.write!(script_path, release_device_sh())
      File.chmod!(script_path, 0o755)

      project_env = project_release_env(project_swift_sources, project_nifs, plugin_archives)
      info_plist = write_release_info_plist!(activated, inputs_dir)
      env = release_env(cfg, otp_root, info_plist, plugin_env, project_env)
      output_dir = Path.expand("_build/mob_release")
      File.mkdir_p!(output_dir)

      # The slim pass strips the OTP libs of MobDev.OtpReleaseLibs' iOS strip
      # set, which never holds one the app's runtime closure needs
      # (MobDev.OtpRequiredApps), and which `mix mob.security_scan` works out
      # the same way. `:ios_release` ignores `mob.exs`'s
      # `exclude_optional_apps`: the script copies every compiled ebin, so the
      # OTP libs those apps need must stay.
      {strip_libs, kept_required} =
        MobDev.OtpReleaseLibs.strip_set(
          :ios,
          MobDev.OtpRequiredApps.for_project(otp_root, :ios_release)
        )

      if slim and kept_required != [] do
        IO.puts("  kept OTP libs the app needs (not slimmed): #{Enum.join(kept_required, ", ")}")
      end

      env = [
        ios_sdk_release_env(MobDev.Toolchain.ios_sdk_defines(sdk_version)),
        {"MOB_RELEASE_OUTPUT_DIR", output_dir},
        {"MOB_SLIM", if(slim, do: "1", else: "0")},
        {"MOB_SLIM_STRIP_LIBS", Enum.join(strip_libs, " ")}
        | env
      ]

      # The script's scratch (objects, the linked binary, the .app, the IPA
      # staging dir: ~100 MB) goes in a directory removed on every exit path,
      # success or failure (MOB-425, the MOB-313 rule for the dev builds).
      # The asset catalog to compile is handed over as MOB_ASSET_CATALOG: a
      # copy carrying the launch screen's icon (MobDev.LaunchIcon).
      #
      # The app config (MobDev.AppConfig) is baked for a release (Insider
      # forced to production, so it refuses the build) into the scratch dir,
      # not `_build`, where a concurrent `mix mob.watch` rewrites it with the
      # dev config; the script copies it over the one in the BEAMs it ships.
      status =
        MobDev.NativeBuild.with_temp_build_dir("release", fn build_dir ->
          app_config = MobDev.AppConfig.write!(Path.join(build_dir, "app_config"), release: true)

          MobDev.LaunchIcon.with_catalog(fn catalog ->
            {_, status} =
              System.cmd("bash", [script_path],
                env: [
                  {"MOB_RELEASE_BUILD_DIR", build_dir},
                  {"MOB_ASSET_CATALOG", catalog},
                  {"MOB_RELEASE_APP_CONFIG", app_config} | env
                ],
                stderr_to_stdout: true,
                into: IO.stream()
              )

            status
          end)
        end)

      if status == 0 do
        app_name = Mix.Project.config()[:app] |> to_string() |> Macro.camelize()
        {:ok, Path.join(output_dir, "#{app_name}.ipa")}
      else
        {:error, "release_device.sh failed — check output above"}
      end
    end
  end

  # The iOS release links a per-app static-NIF driver table compiled from
  # priv/generated/driver_tab_ios.c. The dev build uses Mob's built-in Zig table,
  # so a project that has only ever done dev builds never generates the C file —
  # and `mix mob.regen_driver_tab` defaults to Zig, so the table must be emitted
  # with `--format c`. Without this preflight the build dies deep in release_device.sh
  # with a cryptic `cc: no such file or directory: 'priv/generated/driver_tab_ios.c'`.
  defp check_driver_table do
    path = "priv/generated/driver_tab_ios.c"

    if File.exists?(path) do
      :ok
    else
      {:error,
       """
       #{path} not found.

       The iOS release links a per-app static-NIF driver table. Generate it once:

           mix mob.regen_driver_tab --format c

       then commit priv/generated/driver_tab_{ios,android}.c so release builds are
       reproducible. (The dev build uses Mob's built-in Zig table, so this file is
       only needed for release; `mob.regen_driver_tab` without --format c emits Zig,
       which the release path does not compile.)
       """}
    end
  end

  # The release bundles a copy of ios/Info.plist with the plugins' keys
  # (`write_release_info_plist!/2`); without the file that copy would raise
  # after the OTP download and the plugin archive builds.
  defp check_ios_info_plist do
    if File.exists?("ios/Info.plist") do
      :ok
    else
      {:error, "ios/Info.plist not found. The iOS release bundles it; run from the app's root."}
    end
  end

  # ── Signing config ───────────────────────────────────────────────────────────

  @doc false
  @spec resolve_distribution_signing(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def resolve_distribution_signing(cfg) do
    # See `NativeBuild.check_device_signing_config/1`: the distribution profile
    # must be found by the id the IPA is actually stamped with. Getting this
    # wrong ships an App Store build under the Android applicationId, which for
    # a `com.example.*` id containing an underscore App Store Connect rejects
    # outright.
    bundle_id = MobDev.NativeBuild.ios_bundle_id(cfg)

    with {:ok, identity} <- resolve_dist_identity(cfg[:ios_dist_sign_identity]),
         {:ok, {profile_uuid, team_id}} <-
           resolve_dist_profile(cfg[:ios_dist_profile_uuid], bundle_id, cfg[:ios_team_id]) do
      {:ok,
       cfg
       |> Keyword.put(:ios_dist_sign_identity, identity)
       |> Keyword.put(:ios_dist_profile_uuid, profile_uuid)
       |> Keyword.put(:ios_team_id, team_id)}
    end
  end

  defp resolve_dist_identity(identity) when is_binary(identity), do: {:ok, identity}

  defp resolve_dist_identity(_) do
    case System.cmd("security", ["find-identity", "-v", "-p", "codesigning"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        identities =
          Regex.scan(Regex.compile!("\\d+\\) [0-9A-F]+ \"([^\"]+)\""), output)
          |> Enum.map(fn [_, full] -> full end)
          |> Enum.filter(&String.contains?(&1, "Apple Distribution"))
          |> Enum.uniq()

        case identities do
          [] ->
            {:error,
             """
             No Apple Distribution signing certificate found in the keychain.

             You need a paid Apple Developer Program account ($99/year) to get
             a Distribution certificate. Once enrolled:
               1. Open Xcode → Settings → Accounts → your Apple ID
               2. Click "Manage Certificates" → "+" → "Apple Distribution"
               3. Close Xcode

             Then re-run `mix mob.release`.

             (For development-only builds to your own device, use
             `mix mob.deploy --native` — that uses an Apple Development cert.)
             """}

          [identity] ->
            IO.puts(
              "  #{IO.ANSI.cyan()}Auto-detected distribution identity: #{identity}#{IO.ANSI.reset()}"
            )

            {:ok, identity}

          many ->
            choices = Enum.map_join(many, "\n", &"    #{&1}")

            {:error,
             """
             Multiple distribution identities found — set ios_dist_sign_identity
             in mob.exs:

                 config :mob_dev,
                   ios_dist_sign_identity: "Apple Distribution: You (ABC123XYZ4)"

             Available:
             #{choices}
             """}
        end

      {out, _} ->
        {:error, "security find-identity failed: #{out}"}
    end
  end

  defp resolve_dist_profile(uuid, _bundle_id, team_id)
       when is_binary(uuid) and is_binary(team_id),
       do: {:ok, {uuid, team_id}}

  defp resolve_dist_profile(uuid, bundle_id, _team_id) do
    profile_dirs = [
      Path.expand("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
      Path.expand("~/Library/MobileDevice/Provisioning Profiles")
    ]

    all_profiles =
      Enum.flat_map(profile_dirs, &Path.wildcard(Path.join(&1, "*.mobileprovision")))
      |> Enum.flat_map(&parse_mobileprovision/1)

    case select_dist_profile(all_profiles, uuid, bundle_id) do
      {:ok, %{uuid: u, team_id: t, app_id: aid}} ->
        unless is_binary(uuid) do
          IO.puts(
            "  #{IO.ANSI.cyan()}Auto-detected App Store profile: #{u} (team #{t})#{IO.ANSI.reset()}"
          )

          if String.ends_with?(aid, ".*") do
            IO.puts(
              "  #{IO.ANSI.yellow()}  using wildcard profile — run `mix mob.provision --distribution` to create a dedicated one for #{bundle_id}#{IO.ANSI.reset()}"
            )
          end
        end

        {:ok, {u, t}}

      :none ->
        {:error,
         """
         No App Store provisioning profile found for bundle ID '#{bundle_id}'.

         To create one:
           1. Enroll in the Apple Developer Program (paid, $99/yr)
           2. Run: mix mob.provision --distribution

         Or in Xcode: Settings → Accounts → Download Manual Profiles after
         registering an App Store distribution profile in App Store Connect.
         """}

      {:multiple, many} ->
        choices = Enum.map_join(many, "\n", fn %{uuid: u, app_id: a} -> "    #{u}  (#{a})" end)

        {:error,
         """
         Multiple App Store profiles match '#{bundle_id}' — set
         ios_dist_profile_uuid in mob.exs:

             config :mob_dev,
               ios_dist_profile_uuid: "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"

         Matching profiles:
         #{choices}
         """}
    end
  end

  @doc false
  # Pure kernel of resolve_dist_profile/3: pick the App Store profile from an
  # already-parsed list (the dir scan + parse + user-facing IO stay in the
  # caller). App Store distribution profiles are the ones with NO
  # `ProvisionedDevices` (development + ad-hoc have it) and NO
  # `ProvisionsAllDevices` (enterprise has it). Matches by bundle id — exact
  # `.<bundle_id>` or wildcard `.*`. With an explicit `uuid`, narrows to it;
  # without one, prefers an exact-bundle profile over a wildcard. Returns the
  # winning profile, `:none`, or `{:multiple, list}` for the caller to render.
  @spec select_dist_profile([map()], String.t() | nil, String.t()) ::
          {:ok, map()} | :none | {:multiple, [map()]}
  def select_dist_profile(all_profiles, uuid, bundle_id) do
    app_store_profiles =
      Enum.filter(all_profiles, fn %{
                                     provisioned_devices?: pd,
                                     provisions_all_devices?: pad
                                   } ->
        not pd and not pad
      end)

    matches =
      Enum.filter(app_store_profiles, fn %{app_id: aid} ->
        String.ends_with?(aid, ".#{bundle_id}") or String.ends_with?(aid, ".*")
      end)

    candidates =
      if is_binary(uuid) do
        Enum.filter(matches, &(&1.uuid == uuid))
      else
        # Prefer exact bundle ID over wildcard.
        exact = Enum.filter(matches, &String.ends_with?(&1.app_id, ".#{bundle_id}"))
        if exact != [], do: exact, else: matches
      end

    case candidates do
      [] -> :none
      [profile] -> {:ok, profile}
      many -> {:multiple, many}
    end
  end

  @doc false
  @spec parse_mobileprovision(String.t()) :: [
          %{
            uuid: String.t(),
            app_id: String.t(),
            team_id: String.t(),
            provisioned_devices?: boolean(),
            provisions_all_devices?: boolean()
          }
        ]
  def parse_mobileprovision(path) do
    with {:ok, data} <- File.read(path),
         {s, _} <- :binary.match(data, "<?xml"),
         {e, len} <- :binary.match(data, "</plist>") do
      xml = binary_part(data, s, e - s + len)
      uuid = capture(xml, Regex.compile!("<key>UUID<\\/key>\\s*<string>([^<]+)<\\/string>"))

      app_id =
        capture(
          xml,
          Regex.compile!("<key>application-identifier<\\/key>\\s*<string>([^<]+)<\\/string>")
        )

      team =
        capture(
          xml,
          Regex.compile!("<key>TeamIdentifier<\\/key>\\s*<array>\\s*<string>([^<]+)<\\/string>")
        )

      pd = String.contains?(xml, "<key>ProvisionedDevices</key>")
      pad = String.contains?(xml, "<key>ProvisionsAllDevices</key>")

      case {uuid, app_id, team} do
        {u, a, t} when is_binary(u) and is_binary(a) and is_binary(t) ->
          [
            %{
              uuid: u,
              app_id: a,
              team_id: t,
              provisioned_devices?: pd,
              provisions_all_devices?: pad
            }
          ]

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp capture(xml, regex) do
    case Regex.run(regex, xml) do
      [_, val] -> String.trim(val)
      _ -> nil
    end
  end

  # ── Env for release_device.sh ────────────────────────────────────────────────

  @doc false
  # The whole env `release_device.sh` runs with, minus the two output vars
  # `build_ipa/1` adds. `info_plist` is `write_release_info_plist!/2`'s result,
  # the Info.plist the script bundles and the one the URL types and fonts are
  # computed against, as the dev build computes them against the bundle's
  # merged copy. `plugin_env` is `plugin_release_env/3`'s result and
  # `project_env` is `project_release_env/3`'s. All three are required, so
  # neither the plugins' keys nor the plugin or project inputs can be left out
  # of a release. Public for testing.
  @spec release_env(keyword(), Path.t(), Path.t(), [{String.t(), String.t()}], [
          {String.t(), String.t()}
        ]) :: [{String.t(), String.t()}]
  def release_env(cfg, otp_root, info_plist, plugin_env, project_env) do
    app_atom = Mix.Project.config()[:app]
    app_name = app_atom |> to_string() |> Macro.camelize()
    app_module = to_string(app_atom)
    elixir_lib = MobDev.NativeBuild.__resolve_elixir_lib__(cfg[:elixir_lib])
    epmd_src = cfg[:ios_epmd_build_src] || otp_root

    [
      {"MOB_DIR", Path.expand(cfg[:mob_dir])},
      {"MOB_ELIXIR_LIB", Path.expand(elixir_lib)},
      {"MOB_IOS_DEVICE_OTP_ROOT", otp_root},
      {"MOB_IOS_EPMD_BUILD_SRC", epmd_src},
      {"MOB_IOS_BUNDLE_ID", MobDev.NativeBuild.ios_bundle_id(cfg)},
      {"MOB_IOS_TEAM_ID", cfg[:ios_team_id]},
      {"MOB_IOS_SIGN_IDENTITY", cfg[:ios_dist_sign_identity]},
      {"MOB_IOS_PROFILE_UUID", cfg[:ios_dist_profile_uuid]},
      {"MOB_APP_NAME", app_name},
      {"MOB_APP_MODULE", app_module},
      {"MOB_IOS_INFO_PLIST", info_plist},
      # The current Mix env's build dir (`_build/prod` for a MIX_ENV=prod
      # release), where the script's `mix compile` writes the BEAMs it ships.
      # MIX_ENV/MIX_TARGET make that `mix compile` use the same env: Mix
      # doesn't export MIX_ENV when the env comes from `preferred_envs`.
      {"MOB_BUILD_PATH", Mix.Project.build_path()},
      # exqlite's c_src when the app depends on exqlite, else empty: the script
      # builds and links the SQLite NIF only then, whatever `deps/` or
      # `_build/` still hold from a removed dependency (MOB-609).
      {"MOB_EXQLITE_SRC", MobDev.Exqlite.c_src() || ""},
      {"MIX_ENV", to_string(Mix.env())},
      {"MIX_TARGET", to_string(Mix.target())},
      screenshot_build_env(cfg),
      layout_plist_env(cfg),
      url_types_plist_env(cfg, info_plist)
    ] ++
      ios_fonts_release_env(info_plist, MobDev.NativeBuild.collect_all_fonts()) ++
      plugin_env ++ project_env
  end

  @doc false
  # MOB_IOS_SDK_DEFINES: `-D<name>` for each iOS SDK gate the release's SDK
  # meets (MobDev.Toolchain.ios_sdk_defines/1), which release_device.sh passes
  # to swiftc and every ObjC compile, as the dev builds' -Dios_sdk_defines
  # does (MOB-201). Pure; public for tests.
  @spec ios_sdk_release_env([String.t()]) :: {String.t(), String.t()}
  def ios_sdk_release_env(defines),
    do: {"MOB_IOS_SDK_DEFINES", Enum.map_join(defines, " ", &"-D#{&1}")}

  @doc false
  # Every activated-plugin env var `release_device.sh` reads: the NIF sources and
  # frameworks (`plugin_ios_build_env/1`) and the Swift sources plus bootstrap
  # (`plugin_ios_swift_env_written/3`). Runs the plugin signature, trust and
  # capability gate first, the one the iOS sim, iOS device and Android builds
  # run before linking plugin code (MOB_PLUGIN_SECURITY.md, Layer 2), so a
  # release refuses an unsigned, untrusted or tampered plugin, or one whose
  # Swift imports a framework its manifest doesn't declare, and writes nothing
  # for it.
  @spec plugin_release_env([MobDev.Plugin.Merge.plugin()], Path.t(), Path.t()) ::
          [{String.t(), String.t()}]
  def plugin_release_env(activated, build_file, inputs_dir) do
    MobDev.Plugin.Validator.raise_on_capability_drift!(activated)

    plugin_ios_build_env(activated) ++
      [plugin_ios_swift_env_written(activated, build_file, inputs_dir)]
  end

  @doc false
  # The project's own build inputs and the plugins' cpp_archive NIF archives as
  # the env vars `release_device.sh` reads: what the device build passes as
  # `-Dproject_swift_sources`, `-Dproject_c_nifs` / `-Dproject_rust_libs`, and
  # `-Dplugin_static_libs` (MOB-373). Pure over
  # `NativeBuild.project_swift_sources/1`, `project_nif_build_inputs/1` and
  # `build_plugin_static_archives/4` results. Space-joined and word-split by the
  # script like the other path lists.
  #
  # - `MOB_PROJECT_SWIFT_SOURCES` — compiled into the app's Swift module.
  # - `MOB_PROJECT_NIF_SOURCES` — each `c_src/<name>.c`, compiled by the script's
  #   NIF loop with `-DSTATIC_ERLANG_NIF_LIBNAME=<name>`, so `ERL_NIF_INIT` emits
  #   the `<name>_nif_init` the driver table references.
  # - `MOB_PROJECT_STATIC_LIBS` — cross-compiled Rust/Zig NIF archives and
  #   `:extra_static_libs`; `MOB_PLUGIN_STATIC_LIBS` — cpp_archive plugin
  #   archives. Both go on the link line.
  # - `MOB_DRIVER_TAB_DEFINES` — `-D<guard>` per guarded project NIF built for
  #   this target. A table generated since 0.7.12 selects these rows by target
  #   arch and ignores it; a committed C table from earlier versions wraps them
  #   in `#ifdef <guard>` and needs it.
  @spec project_release_env([Path.t()], map(), [Path.t()]) :: [{String.t(), String.t()}]
  def project_release_env(swift_sources, project_nifs, plugin_archives) do
    [
      {"MOB_PROJECT_SWIFT_SOURCES", Enum.join(swift_sources, " ")},
      {"MOB_PROJECT_NIF_SOURCES", Enum.map_join(project_nifs.c_sources, " ", &elem(&1, 1))},
      {"MOB_PROJECT_STATIC_LIBS", Enum.join(project_nifs.static_libs, " ")},
      {"MOB_PLUGIN_STATIC_LIBS", Enum.join(plugin_archives, " ")},
      {"MOB_DRIVER_TAB_DEFINES", Enum.map_join(project_nifs.guarded, " ", &"-D#{&1.guard}")}
    ]
  end

  @doc false
  # I/O edge for `plugin_ios_swift_env/3`: reads `build_file` (the app's
  # `ios/build_device.zig`) and, when the bootstrap is needed, writes it into
  # `inputs_dir`, then hands the pure function the answers. The write is the
  # dev device build's idempotent one at the dev build's path
  # (`NativeBuild.ios_build_inputs_dir(:ios_device)`), so a release neither
  # leaves a half-written file nor invalidates the dev build's zig cache
  # (`decisions/2026-10-01-ios-build-sources-stable-app-dir-removed.md`).
  @spec plugin_ios_swift_env_written([MobDev.Plugin.Merge.plugin()], Path.t(), Path.t()) ::
          {String.t(), String.t()}
  def plugin_ios_swift_env_written(activated, build_file, inputs_dir) do
    bootstrap_path = Path.join(inputs_dir, "mob_plugin_bootstrap.swift")
    supports_plugins? = MobDev.NativeBuild.ios_build_file_supports_plugins?(build_file)

    if MobDev.NativeBuild.ios_plugin_swift_mode(activated, supports_plugins?) != :none do
      MobDev.NativeBuild.write_build_input!(
        bootstrap_path,
        MobDev.Plugin.IOSBootstrap.swift_source(activated)
      )
    end

    plugin_ios_swift_env(activated, supports_plugins?, bootstrap_path)
  end

  @doc false
  # The project's ios/Info.plist with the activated plugins' keys
  # (`NativeBuild.apply_plugin_plist_keys!/2`, the dev bundles' merge), written
  # to `inputs_dir` as `release_Info.plist`; `release_env/5` hands its path to
  # release_device.sh, which bundles it. Without it a release shipped
  # ios/Info.plist as written, without a plugin's privacy strings or Bonjour
  # service types. The project's file is left alone. Overwritten by each
  # release before the script reads it, so a file left by an earlier one is
  # never bundled.
  @spec write_release_info_plist!([MobDev.Plugin.Merge.plugin()], Path.t()) :: Path.t()
  def write_release_info_plist!(activated, inputs_dir) do
    info_plist = Path.join(inputs_dir, "release_Info.plist")
    File.cp!("ios/Info.plist", info_plist)
    MobDev.NativeBuild.apply_plugin_plist_keys!(info_plist, activated)
    info_plist
  end

  @doc false
  # `mob.exs` `ios_target_devices` / `orientations` (or `ios_orientations`) / `multi_window` as
  # newline-separated PlistBuddy commands; `release_device.sh` runs them on the
  # bundle's Info.plist exactly as the dev build does
  # (`MobDev.IosLayoutPlist.apply!/2`). Empty when no key is set. Raises on an
  # invalid value. Pure.
  @spec layout_plist_env(keyword()) :: {String.t(), String.t()}
  def layout_plist_env(cfg),
    do:
      {"MOB_IOS_LAYOUT_PLIST_COMMANDS",
       Enum.join(MobDev.IosLayoutPlist.plist_commands(cfg), "\n")}

  @doc false
  # `mob.exs` `url_schemes` as newline-separated PlistBuddy commands computed
  # from `plist_path` (`write_release_info_plist!/2`'s file, which
  # release_device.sh copies into the bundle unchanged as far as
  # CFBundleURLTypes goes):
  # `MobDev.UrlSchemes.bundle_plist_commands!/3`, the dev build's commands, under
  # the iOS bundle id as CFBundleURLName. Empty without reading the plist when
  # `url_schemes` is unset. Raises on an invalid value.
  @spec url_types_plist_env(keyword(), Path.t()) :: {String.t(), String.t()}
  def url_types_plist_env(cfg, plist_path) do
    commands =
      MobDev.UrlSchemes.bundle_plist_commands!(
        plist_path,
        cfg,
        MobDev.NativeBuild.ios_bundle_id(cfg)
      )

    {"MOB_IOS_URL_TYPES_PLIST_COMMANDS", Enum.join(commands, "\n")}
  end

  @doc false
  # The app's, plugins' and styles' fonts (`NativeBuild.collect_all_fonts/0`) as
  # the two env vars release_device.sh bundles them from, so a release ships
  # the fonts a dev build does (MOB-480). Values are base64, so any path or
  # name survives the env and the script's `read` intact:
  #
  # - `MOB_IOS_FONT_FILES` — one `<base64 absolute source> <base64 bundle name>`
  #   line per font, from `NativeBuild.ios_font_copies!/1` (the dev build's
  #   collision and name checks).
  # - `MOB_IOS_UI_APP_FONTS` — one base64 bundle name per line for each name
  #   `plist_path` (`write_release_info_plist!/2`'s file, copied into the
  #   bundle as is) doesn't already list in UIAppFonts, so the result matches
  #   the dev build's `Assets.merge_ui_app_fonts/2`. The script adds each with
  #   `plutil -insert`, the name a single argument, never parsed.
  #
  # Both empty without reading the plist when there are no fonts.
  @spec ios_fonts_release_env(Path.t(), [Path.t()]) :: [{String.t(), String.t()}]
  def ios_fonts_release_env(plist_path, fonts) do
    case MobDev.NativeBuild.ios_font_copies!(fonts) do
      [] ->
        [{"MOB_IOS_FONT_FILES", ""}, {"MOB_IOS_UI_APP_FONTS", ""}]

      copies ->
        listed = ui_app_fonts!(plist_path)

        names =
          copies |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.reject(&(&1 in listed))

        [
          {"MOB_IOS_FONT_FILES",
           Enum.map_join(copies, "\n", fn {src, dest} ->
             Base.encode64(Path.expand(src)) <> " " <> Base.encode64(dest)
           end)},
          {"MOB_IOS_UI_APP_FONTS", Enum.map_join(names, "\n", &Base.encode64/1)}
        ]
    end
  end

  # The UIAppFonts entries of the plist at `path`, decoded by plutil so a
  # binary plist and XML-escaped names compare as the bundle will see them.
  # `[]` without running plutil when the file never mentions the key (both
  # plist formats store key strings as plain ASCII).
  defp ui_app_fonts!(path) do
    if path |> File.read!() |> String.contains?("UIAppFonts") do
      case System.cmd("plutil", ["-extract", "UIAppFonts", "json", "-o", "-", path],
             stderr_to_stdout: true
           ) do
        {json, 0} ->
          :json.decode(json)

        {output, _} ->
          Mix.raise("plutil couldn't read UIAppFonts from #{path}: #{String.trim(output)}")
      end
    else
      []
    end
  end

  @doc false
  # Opt-in to shipping mob's public-API `screenshot` NIF in the release build (stripped
  # by default with the rest of the test harness). Drives `-DMOB_ENABLE_SCREENSHOT` on
  # the mob_nif.m compile in `release_device.sh`. Enabled only by
  # `config :mob_dev, ios_release_screenshot: true` — an agent can then SEE a shipped
  # app's screen to error-correct, but the private input-synthesis NIFs (tap/type) stay
  # stripped regardless. Shipping a remotely-triggerable capture must be a conscious
  # choice, so it defaults off. Pure so it's unit-tested.
  @spec screenshot_build_env(keyword()) :: {String.t(), String.t()}
  def screenshot_build_env(cfg),
    do: {"MOB_ENABLE_SCREENSHOT", if(cfg[:ios_release_screenshot], do: "1", else: "")}

  @doc false
  # Env vars that drive `release_device.sh`'s activated-plugin NIF compile + link
  # step. Pure over the activated-plugin list (each `{plugin_dir, manifest}`, the
  # shape `MobDev.Plugin.activated/0` returns) so it can be unit-tested without a
  # real deps tree.
  #
  # - `MOB_PLUGIN_IOS_NIF_SOURCES` — space-joined absolute paths of each activated
  #   plugin's iOS C/ObjC NIF source (`priv/native/ios/<module>.m`). The generated
  #   `driver_tab_ios` references every activated plugin's `<module>_nif_init`, so
  #   the release link fails with "Undefined symbols: _<module>_nif_init" unless
  #   these are compiled in. Each source's basename is the NIF libname → the script
  #   compiles it with `-DSTATIC_ERLANG_NIF_LIBNAME=<basename>` so `ERL_NIF_INIT`
  #   emits `<basename>_nif_init`, matching the table. Mirrors the dev path's
  #   `build.zig -Dplugin_c_nifs` (`MobDev.Plugin.Merge.nif_sources/2`).
  # - `MOB_PLUGIN_IOS_FRAMEWORKS` — space-joined union of the frameworks the
  #   activated plugins' iOS code drives. Belt-and-suspenders: the sources are
  #   compiled with `-fmodules` (Clang autolinks every imported framework), and
  #   these are also passed explicitly to the linker.
  @spec plugin_ios_build_env([MobDev.Plugin.Merge.plugin()]) :: [{String.t(), String.t()}]
  def plugin_ios_build_env(activated) do
    sources = activated |> MobDev.Plugin.Merge.nif_sources(:ios) |> Enum.map(&Path.expand/1)
    frameworks = MobDev.Plugin.Merge.ios_frameworks(activated)

    [
      {"MOB_PLUGIN_IOS_NIF_SOURCES", Enum.join(sources, " ")},
      {"MOB_PLUGIN_IOS_FRAMEWORKS", Enum.join(frameworks, " ")}
    ]
  end

  @doc false
  # `MOB_PLUGIN_IOS_SWIFT_SOURCES` — the extra Swift files `release_device.sh`
  # compiles into the app's Swift module (the single swiftc step over
  # `$MOB_DIR/ios/*.swift`). Pure: `bootstrap_path` is where the caller has
  # written, or will write, the generated bootstrap; this never touches disk.
  #
  # The bootstrap defines `mob_register_plugins()`, which the generated
  # `AppDelegate.m` calls unconditionally. Without it in the link the release
  # fails with "Undefined symbols: _mob_register_plugins" — for an app with no
  # plugins at all, and for one whose plugins ship Swift views. The dev builds
  # already pass the same files as `-Dplugin_swift_files`; the which-files rule
  # is `NativeBuild.ios_plugin_swift_mode/2`, shared so the two paths agree
  # (MOB-7), including for a legacy scaffold whose `ios/build_device.zig` lacks
  # the `plugin_swift_files` option and whose AppDelegate never calls the symbol:
  #
  # - plugins activated → their Swift files (absolute) + the bootstrap
  # - none, plugin-aware build file → just the bootstrap
  # - none, legacy build file → empty
  #
  # Space-joined like `MOB_PLUGIN_IOS_NIF_SOURCES`, and word-split unquoted by
  # the script, so a path containing a space is unsupported here as it is there.
  # Plugin frameworks need nothing new: `MOB_PLUGIN_IOS_FRAMEWORKS` already
  # reaches the link.
  @spec plugin_ios_swift_env([MobDev.Plugin.Merge.plugin()], boolean(), Path.t()) ::
          {String.t(), String.t()}
  def plugin_ios_swift_env(activated, build_file_supports_plugins?, bootstrap_path) do
    files =
      case MobDev.NativeBuild.ios_plugin_swift_mode(activated, build_file_supports_plugins?) do
        :with_plugins ->
          Enum.map(MobDev.Plugin.Merge.swift_files(activated), &Path.expand/1) ++
            [bootstrap_path]

        :bootstrap_only ->
          [bootstrap_path]

        :none ->
          []
      end

    {"MOB_PLUGIN_IOS_SWIFT_SOURCES", Enum.join(files, " ")}
  end

  # ── Preflight ────────────────────────────────────────────────────────────────

  defp check_macos do
    case :os.type() do
      {:unix, :darwin} -> :ok
      _ -> {:error, "mix mob.release is only supported on macOS (Xcode is required)."}
    end
  end

  defp check_xcrun do
    if System.find_executable("xcrun") do
      :ok
    else
      {:error, "xcrun not found on PATH — install Xcode and run `xcode-select --install`."}
    end
  end

  # ── release_device.sh ────────────────────────────────────────────────────────

  @doc false
  # Public for testing — `mob_dev/test/mob_dev/release_script_test.exs`
  # asserts the shape of the generated script (strip-from-bundle, full
  # DT* set, ditto packaging, etc.) so accidental regressions of any of
  # the App Store validator fixes get caught at `mix test` time rather
  # than in a TestFlight upload round trip.
  @spec release_device_sh() :: String.t()
  def release_device_sh do
    ~S"""
    #!/bin/bash
    # ios/release_device.sh — App Store / TestFlight build for Mob (generated
    # by `mix mob.release`). Mirrors build_device.sh but with distribution
    # signing, no EPMD, no distribution BEAM args, and IPA packaging.
    set -e
    cd "$(dirname "$0")/.."

    MOB_DIR="${MOB_DIR:?MOB_DIR not set}"
    ELIXIR_LIB=$(elixir -e "IO.puts(Path.dirname(to_string(:code.lib_dir(:elixir))))" 2>/dev/null)
    if [ -z "$ELIXIR_LIB" ] || [ ! -d "$ELIXIR_LIB/elixir/ebin" ]; then
        ELIXIR_LIB="${MOB_ELIXIR_LIB:?MOB_ELIXIR_LIB not set}"
    fi
    OTP_ROOT="${MOB_IOS_DEVICE_OTP_ROOT:?MOB_IOS_DEVICE_OTP_ROOT not set}"
    BUNDLE_ID="${MOB_IOS_BUNDLE_ID:?bundle_id not set}"
    TEAM_ID="${MOB_IOS_TEAM_ID:?ios_team_id not set}"
    SIGN_IDENTITY="${MOB_IOS_SIGN_IDENTITY:?distribution signing identity not set}"
    PROFILE_UUID="${MOB_IOS_PROFILE_UUID:?App Store profile UUID not set}"
    APP_NAME="${MOB_APP_NAME:?MOB_APP_NAME not set}"
    APP_MODULE="${MOB_APP_MODULE:?MOB_APP_MODULE not set}"
    OUTPUT_DIR="${MOB_RELEASE_OUTPUT_DIR:?MOB_RELEASE_OUTPUT_DIR not set}"
    BUILD_LIB="${MOB_BUILD_PATH:?MOB_BUILD_PATH not set}/lib"
    """ <>
      release_scratch_sh() <>
      "# exqlite's SQLite defines (MobDev.Exqlite, MOB-487)\n" <>
      "SQLITE_CFLAGS=\"#{Enum.join(MobDev.Exqlite.cflags(), " ")}\"\n" <>
      ~S"""

      ERTS_VSN=$(ls "$OTP_ROOT" | grep '^erts-' | sort -V | tail -1)
      [ -z "$ERTS_VSN" ] && echo "ERROR: No erts-* in $OTP_ROOT" && exit 1
      OTP_RELEASE=$(ls "$OTP_ROOT/releases" 2>/dev/null | grep -E '^[0-9]+$' | sort -V | tail -1)
      [ -z "$OTP_RELEASE" ] && echo "ERROR: No releases/<N>/ in $OTP_ROOT" && exit 1
      echo "=== RELEASE: ERTS=$ERTS_VSN OTP=$OTP_RELEASE App=$APP_NAME Bundle=$BUNDLE_ID ==="

      BEAMS_DIR="$OTP_ROOT/$APP_MODULE"
      SDKROOT=$(xcrun -sdk iphoneos --show-sdk-path)
      HOSTCC=$(xcrun -find cc)
      CC="$HOSTCC -arch arm64 -miphoneos-version-min=17.0 -isysroot $SDKROOT"

      IFLAGS="-I$OTP_ROOT/$ERTS_VSN/include \
              -I$OTP_ROOT/$ERTS_VSN/include/internal \
              -I$MOB_DIR/ios"

      LIBS="
        $OTP_ROOT/$ERTS_VSN/lib/libbeam.a
        $OTP_ROOT/$ERTS_VSN/lib/internal/liberts_internal_r.a
        $OTP_ROOT/$ERTS_VSN/lib/internal/libethread.a
        $OTP_ROOT/$ERTS_VSN/lib/libzstd.a
        $OTP_ROOT/$ERTS_VSN/lib/libepcre.a
        $OTP_ROOT/$ERTS_VSN/lib/libryu.a
        $OTP_ROOT/$ERTS_VSN/lib/asn1rt_nif.a
        $OTP_ROOT/$ERTS_VSN/lib/crypto.a
        $OTP_ROOT/$ERTS_VSN/lib/libcrypto.a
      "

      echo "=== Compiling Erlang/Elixir ==="
      mix compile

      echo "=== Copying BEAM files to $BEAMS_DIR ==="
      mkdir -p "$BEAMS_DIR"
      # A dev device build by mob_dev < 0.7.30 compiled no-op ssl and crypto
      # shims into this (reused) dir for LiveView apps; on -pa they shadow
      # lib/ssl-* and lib/crypto-* (the shim's verify/5 always returned true).
      rm -f "$BEAMS_DIR/ssl.beam" "$BEAMS_DIR/ssl.app" "$BEAMS_DIR/crypto.beam" "$BEAMS_DIR/crypto.app"
      if ! ls "$BUILD_LIB"/*/ebin >/dev/null 2>&1; then
          echo "ERROR: no compiled BEAMs under $BUILD_LIB" >&2
          exit 1
      fi
      for lib_dir in "$BUILD_LIB"/*/ebin; do
          cp "$lib_dir"/* "$BEAMS_DIR/" 2>/dev/null || true
      done
      # The release's app config (MobDev.AppConfig, release: true), written
      # outside _build so a concurrent `mix mob.watch` can't swap in the dev
      # config; it replaces the copy that came with the app's ebin.
      cp "${MOB_RELEASE_APP_CONFIG:?MOB_RELEASE_APP_CONFIG not set}" "$BEAMS_DIR/mob_app_config.beam"

      SQLITE_STATIC_LIB=""
      if [ -n "$MOB_EXQLITE_SRC" ]; then
          EXQLITE_VSN=$(grep '"exqlite"' mix.lock \
              | grep -o '"[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*"' | head -1 | tr -d '"')
          [ -z "$EXQLITE_VSN" ] && EXQLITE_VSN=$(grep -o '{vsn,"[^"]*"}' \
              "$BUILD_LIB/exqlite/ebin/exqlite.app" | grep -o '"[^"]*"' | tr -d '"')
          EXQLITE_LIB_DIR="$OTP_ROOT/lib/exqlite-${EXQLITE_VSN}"
          rm -rf "$OTP_ROOT/lib/exqlite-"*
          mkdir -p "$EXQLITE_LIB_DIR/ebin" "$EXQLITE_LIB_DIR/priv"
          cp "$BUILD_LIB"/exqlite/ebin/*.beam "$EXQLITE_LIB_DIR/ebin/"
          cp "$BUILD_LIB/exqlite/ebin/exqlite.app" "$EXQLITE_LIB_DIR/ebin/"

          EXQLITE_SRC="$MOB_EXQLITE_SRC"
          BUILD_DIR_TMP="$MOB_RELEASE_SCRATCH/exqlite"
          mkdir -p "$BUILD_DIR_TMP"
          $CC -I "$EXQLITE_SRC" -I "$OTP_ROOT/$ERTS_VSN/include" \
              -I "$OTP_ROOT/$ERTS_VSN/include/internal" \
              $SQLITE_CFLAGS -DSTATIC_ERLANG_NIF_LIBNAME=sqlite3_nif \
              -Wno-\#warnings \
              -c "$EXQLITE_SRC/sqlite3_nif.c" -o "$BUILD_DIR_TMP/sqlite3_nif.o"
          $CC -I "$EXQLITE_SRC" $SQLITE_CFLAGS -Wno-\#warnings \
              -c "$EXQLITE_SRC/sqlite3.c" -o "$BUILD_DIR_TMP/sqlite3.o"
          $(xcrun -find ar) rcs "$EXQLITE_LIB_DIR/priv/sqlite3_nif.a" \
              "$BUILD_DIR_TMP/sqlite3_nif.o" "$BUILD_DIR_TMP/sqlite3.o"
          SQLITE_STATIC_LIB="$EXQLITE_LIB_DIR/priv/sqlite3_nif.a"
      fi

      # Real crypto + ssl (no shims). The iOS OTP cache ships crypto-5.9 and
      # ssl-11.7 (NOT in the slim-strip list below) and the crypto NIF is
      # statically linked via crypto.a, so the real beams work on device. The
      # old md5-only crypto shim + no-op ssl shim used to be compiled into
      # BEAMS_DIR, where (being on the prepended -pa path) they SHADOWED the
      # real beams in lib/{crypto,ssl}-*/ebin. That broke TLS: real ssl needs
      # ciphers crypto can't provide, and the ssl shim didn't even export
      # versions/0 — so Mint hit `:ssl.versions/0 undefined`, every HTTPS
      # request crashed, and the orchestra SSE never connected on device.
      # Removing the shims lets the real, NIF-backed crypto + ssl load.

      echo "=== Copying Elixir stdlib ==="
      mkdir -p "$OTP_ROOT/lib/elixir/ebin" "$OTP_ROOT/lib/logger/ebin"
      cp "$ELIXIR_LIB/elixir/ebin/"*.beam    "$OTP_ROOT/lib/elixir/ebin/"
      cp "$ELIXIR_LIB/elixir/ebin/elixir.app" "$OTP_ROOT/lib/elixir/ebin/"
      cp "$ELIXIR_LIB/logger/ebin/"*.beam    "$OTP_ROOT/lib/logger/ebin/"
      cp "$ELIXIR_LIB/logger/ebin/logger.app" "$OTP_ROOT/lib/logger/ebin/"
      cp "$ELIXIR_LIB/eex/ebin/"*.beam  "$BEAMS_DIR/" 2>/dev/null || true
      cp "$ELIXIR_LIB/eex/ebin/eex.app" "$BEAMS_DIR/" 2>/dev/null || true

      # runtime_tools, asn1 and public_key come from the runtime tarball (every
      # current one ships them). They used to be copied from the host here,
      # which could replace the runtime's patched public_key with the
      # build machine's (MOB-493).

      echo "=== Copying priv (migrations, assets, bundled ebins, app priv) ==="
      if [ -d "assets" ]; then
          mix assets.build
      fi
      # Ship the WHOLE priv/ to the device, not just repo/migrations + static.
      # Apps that bundle extra runtime assets under priv/ — e.g. :mix/:hex ebins
      # for on-device Mix.install, or a vendored library's priv/static (Livebook) —
      # need those on device too. Mirrors the Android deployer, which pushes all
      # of priv/. (Previously only priv/repo/migrations and priv/static shipped,
      # so priv/mix, priv/hex, priv/<lib>/... silently never reached the device.)
      if [ -d "priv" ]; then
          mkdir -p "$BEAMS_DIR/priv"
          rsync -a "priv/" "$BEAMS_DIR/priv/"
      fi

      APP_VSN=$(grep -o '{vsn,"[^"]*"}' "$BEAMS_DIR/${APP_MODULE}.app" | grep -o '"[^"]*"' | tr -d '"')
      if [ -n "$APP_VSN" ]; then
          APP_LIB_DIR="$OTP_ROOT/lib/${APP_MODULE}-${APP_VSN}"
          rm -rf "$APP_LIB_DIR"
          mkdir -p "$APP_LIB_DIR/ebin"
          cp "$BEAMS_DIR/${APP_MODULE}.app" "$APP_LIB_DIR/ebin/"
          if [ -d "$BEAMS_DIR/priv" ]; then
              rsync -a "$BEAMS_DIR/priv/" "$APP_LIB_DIR/priv/"
          fi
      fi

      cp "$MOB_DIR/assets/logo/logo_dark.png"  "$OTP_ROOT/mob_logo_dark.png"  2>/dev/null || true
      cp "$MOB_DIR/assets/logo/logo_light.png" "$OTP_ROOT/mob_logo_light.png" 2>/dev/null || true

      echo "=== Compiling native sources (release: -DMOB_RELEASE, no EPMD) ==="
      SWIFT_BRIDGING="$MOB_DIR/ios/MobDemo-Bridging-Header.h"

      # MOB_IOS_SDK_DEFINES: -DMOB_IOS_SDK_<MAJOR>_<MINOR> for each iOS SDK gate
      # this SDK meets (MobDev.Toolchain), on swiftc and every ObjC compile as
      # the dev builds pass them (MOB-201). mob's code for a newer SDK's API is
      # compiled only when its define is set.
      $CC -fobjc-arc -fmodules $IFLAGS $MOB_IOS_SDK_DEFINES \
          -c "$MOB_DIR/ios/MobNode.m" -o "$BUILD_DIR/MobNode.o"

      xcrun -sdk iphoneos swiftc \
          -target arm64-apple-ios17.0 \
          -module-name "$APP_NAME" \
          -emit-objc-header -emit-objc-header-path "$BUILD_DIR/MobApp-Swift.h" \
          -import-objc-header "$SWIFT_BRIDGING" \
          -I "$MOB_DIR/ios" \
          -parse-as-library -wmo \
          -O \
          $MOB_IOS_SDK_DEFINES \
          "$MOB_DIR"/ios/*.swift \
          $MOB_PLUGIN_IOS_SWIFT_SOURCES \
          $MOB_PROJECT_SWIFT_SOURCES \
          -c -o "$BUILD_DIR/swift_mob.o"

      # MOB_RELEASE on mob_nif.m strips the test harness (synthetic-input
      # NIFs that use private UIKit selectors — App Store auto-rejects).
      # MOB_ENABLE_SCREENSHOT (set when `ios_release_screenshot: true`) opts the
      # public-API screenshot NIF back in — it stays stripped otherwise. `${VAR:+flag}`
      # expands to the flag only when VAR is non-empty, so the default build is byte-identical.
      $CC -fobjc-arc -fmodules $IFLAGS $MOB_IOS_SDK_DEFINES \
          -I "$BUILD_DIR" -DSTATIC_ERLANG_NIF -DMOB_RELEASE \
          ${MOB_ENABLE_SCREENSHOT:+-DMOB_ENABLE_SCREENSHOT} \
          -c "$MOB_DIR/ios/mob_nif.m" -o "$BUILD_DIR/mob_nif.o"

      # MOB_RELEASE on mob_beam.m drops -name/-setcookie/-kernel-dist BEAM
      # args + EPMD thread (no Erlang distribution surface in shipped apps).
      $CC -fobjc-arc -fmodules $IFLAGS $MOB_IOS_SDK_DEFINES \
          -DMOB_BUNDLE_OTP \
          -DMOB_RELEASE \
          -DERTS_VSN=\"$ERTS_VSN\" \
          -DOTP_RELEASE=\"$OTP_RELEASE\" \
          -c "$MOB_DIR/ios/mob_beam.m" -o "$BUILD_DIR/mob_beam.o"

      SQLITE_FLAG=""
      [ -n "$SQLITE_STATIC_LIB" ] && SQLITE_FLAG="-DMOB_STATIC_SQLITE_NIF"
      # driver_tab now lives in priv/generated (per-app, regenerated via
      # `mix mob.regen_driver_tab --format c`), not $MOB_DIR/ios.
      # MOB_DRIVER_TAB_DEFINES: -D<guard> for each guarded project NIF built for
      # this target, so its #ifdef'd row stays in the table (MOB-373).
      $CC $IFLAGS $SQLITE_FLAG $MOB_DRIVER_TAB_DEFINES \
          -c "priv/generated/driver_tab_ios.c" -o "$BUILD_DIR/driver_tab_ios.o"

      $CC -fobjc-arc -fmodules $IFLAGS $MOB_IOS_SDK_DEFINES \
          -I "$BUILD_DIR" \
          -c ios/AppDelegate.m -o "$BUILD_DIR/AppDelegate.o"

      $CC -fobjc-arc -fmodules $IFLAGS $MOB_IOS_SDK_DEFINES \
          -c ios/beam_main.m -o "$BUILD_DIR/beam_main.o"

      # erl_errno_id stub: BEAM's erl_posix_str.o references
      # erl_errno_id_unknown but the bundled OTP doesn't define it. Weak so
      # an OTP-internal definition wins if one ever appears. Written with
      # printf (not a heredoc) to stay cleanly indentable inside this
      # Elixir \""" string. NOTE the single backslash: this is a ~S (raw) heredoc,
      # so '%s\\n' would reach bash verbatim and printf would emit a literal
      # backslash-n into the C file (clang then rejects `}\n`). '%s\n' emits a real
      # newline.
      printf '%s\n' '__attribute__((weak)) const char *erl_errno_id_unknown(int error) { (void)error; return "unknown"; }' > "$BUILD_DIR/erl_errno_id_compat.c"
      $CC $IFLAGS -c "$BUILD_DIR/erl_errno_id_compat.c" -o "$BUILD_DIR/erl_errno_id_compat.o"

      # ── Activated-plugin and project C/ObjC NIFs ──────────────────────────────
      # driver_tab_ios references each activated plugin's and each project NIF's
      # <module>_nif_init; those definitions live in the plugin's iOS NIF source
      # (priv/native/ios/<module>.m, lang: :objc) or the project's c_src/<name>.c.
      # The dev build compiles these via build.zig -Dplugin_c_nifs and
      # -Dproject_c_nifs; the release build must do the same or the final link dies
      # with "Undefined symbols: _<module>_nif_init". The source basename is the NIF
      # libname → -DSTATIC_ERLANG_NIF_LIBNAME=<name> makes ERL_NIF_INIT emit
      # <name>_nif_init (erl_nif.h derives STATIC_ERLANG_NIF from it; passing both
      # redefines it). -fmodules lets Clang autolink every framework the source
      # @imports (a plugin may import frameworks beyond its manifest's declared set,
      # e.g. Accelerate). -Os as the device build compiles NIF sources.
      # An ObjC NIF (.m) gets MOB_IOS_SDK_DEFINES, as build_device.zig compiles
      # it through addObjcObject; a C NIF doesn't, as zig cc compiles it there.
      PLUGIN_OBJS=""
      for SRC in $MOB_PLUGIN_IOS_NIF_SOURCES $MOB_PROJECT_NIF_SOURCES; do
          NAME=$(basename "$SRC"); NAME="${NAME%.*}"
          case "$SRC" in
              *.m) ARC="-fobjc-arc"; SDK_DEFINES="$MOB_IOS_SDK_DEFINES" ;;
              *)   ARC=""; SDK_DEFINES="" ;;
          esac
          echo "  NIF: $NAME  ($SRC)"
          $CC $ARC $SDK_DEFINES -Os -fmodules $IFLAGS \
              -DSTATIC_ERLANG_NIF_LIBNAME="$NAME" \
              -c "$SRC" -o "$BUILD_DIR/$NAME.o"
          PLUGIN_OBJS="$PLUGIN_OBJS $BUILD_DIR/$NAME.o"
      done

      # Frameworks the activated plugins declare (explicit, alongside -fmodules
      # autolink above): -framework <FW> for each unique name.
      PLUGIN_FRAMEWORK_FLAGS=""
      for FW in $MOB_PLUGIN_IOS_FRAMEWORKS; do
          PLUGIN_FRAMEWORK_FLAGS="$PLUGIN_FRAMEWORK_FLAGS -Xlinker -framework -Xlinker $FW"
      done

      # -dead_strip as the dev builds link (mob_new's ios/build.zig and
      # build_device.zig), so a release keeps exactly the code a dev build keeps.
      # A dangling reference in code dead-stripping removes (MOB-470) is caught
      # before any link by MobDev.Plugin.IosLinkCheck on the plugin's archive.
      # See decisions/2026-10-13-ios-release-dead-strips-and-plugin-link-check.md.
      echo "=== Linking $APP_NAME (release, no EPMD) ==="
      xcrun -sdk iphoneos swiftc \
          -target arm64-apple-ios17.0 \
          "$BUILD_DIR/driver_tab_ios.o" \
          "$BUILD_DIR/MobNode.o" \
          "$BUILD_DIR/swift_mob.o" \
          "$BUILD_DIR/mob_nif.o" \
          "$BUILD_DIR/mob_beam.o" \
          "$BUILD_DIR/AppDelegate.o" \
          "$BUILD_DIR/beam_main.o" \
          "$BUILD_DIR/erl_errno_id_compat.o" \
          $PLUGIN_OBJS \
          $LIBS \
          "$SQLITE_STATIC_LIB" \
          $MOB_PROJECT_STATIC_LIBS \
          $MOB_PLUGIN_STATIC_LIBS \
          -lz -lc++ -lpthread \
          -Xlinker -framework -Xlinker UIKit \
          -Xlinker -framework -Xlinker Foundation \
          -Xlinker -framework -Xlinker CoreGraphics \
          -Xlinker -framework -Xlinker QuartzCore \
          -Xlinker -framework -Xlinker SwiftUI \
          $PLUGIN_FRAMEWORK_FLAGS \
          -Xlinker -dead_strip \
          -o "$BUILD_DIR/$APP_NAME"

      echo "=== Building .app bundle ==="
      APP="$BUILD_DIR/$APP_NAME.app"
      rm -rf "$APP"
      mkdir -p "$APP"
      cp "$BUILD_DIR/$APP_NAME" "$APP/"

      # ios/Info.plist with the activated plugins' keys
      # (write_release_info_plist!/2).
      cp "${MOB_IOS_INFO_PLIST:?MOB_IOS_INFO_PLIST not set}" "$APP/Info.plist"
      /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
      /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $APP_NAME"   "$APP/Info.plist"
      /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME"         "$APP/Info.plist"

      # mob.exs ios_target_devices / orientations / multi_window
      # (MobDev.IosLayoutPlist): one PlistBuddy command per line. A Delete of an
      # absent key fails harmlessly; a Print checks that multi_window: true has a
      # scene manifest to extend; any other failure stops the build (set -e).
      # Runs before the UIDeviceFamily default below, which then sees the key and
      # keeps it.
      if [ -n "$MOB_IOS_LAYOUT_PLIST_COMMANDS" ]; then
          while IFS= read -r CMD; do
              case "$CMD" in
                  "Delete "*) /usr/libexec/PlistBuddy -c "$CMD" "$APP/Info.plist" 2>/dev/null || true ;;
                  "Print "*)  /usr/libexec/PlistBuddy -c "$CMD" "$APP/Info.plist" >/dev/null 2>&1 || {
                                  echo "error: mob.exs multi_window: true needs UIApplicationSceneManifest -> UISceneConfigurations -> UIWindowSceneSessionRoleApplication (a SceneDelegate) in ios/Info.plist. Copy the UIApplicationSceneManifest dict from a newly generated app's ios/Info.plist (mix mob.new), or set multi_window: false" >&2
                                  exit 1
                              } ;;
                  *)          /usr/libexec/PlistBuddy -c "$CMD" "$APP/Info.plist" ;;
              esac
          done <<< "$MOB_IOS_LAYOUT_PLIST_COMMANDS"
      fi

      # mob.exs url_schemes (MobDev.UrlSchemes): PlistBuddy Adds computed from
      # the Info.plist copied above, appending one CFBundleURLTypes entry after
      # the app's own and skipping schemes it declares. Every command must
      # succeed (set -e).
      if [ -n "$MOB_IOS_URL_TYPES_PLIST_COMMANDS" ]; then
          while IFS= read -r CMD; do
              /usr/libexec/PlistBuddy -c "$CMD" "$APP/Info.plist"
          done <<< "$MOB_IOS_URL_TYPES_PLIST_COMMANDS"
      fi

      # The app's, plugins' and styles' fonts (MOB-480), as the dev bundle has
      # them: each file at the .app root under its bundle name, and listed in
      # UIAppFonts so iOS registers it at launch. Computed in Elixir
      # (MobDev.Release.ios_fonts_release_env/2), every value base64 so no path
      # or name is split or parsed here; plutil takes each name as one argument.
      # Every step must succeed (set -e).
      if [ -n "$MOB_IOS_FONT_FILES" ]; then
          FONT_COUNT=0
          while read -r SRC_B64 DEST_B64; do
              SRC=$(printf '%s' "$SRC_B64" | base64 --decode)
              DEST=$(printf '%s' "$DEST_B64" | base64 --decode)
              cp "$SRC" "$APP/$DEST"
              FONT_COUNT=$((FONT_COUNT + 1))
          done <<< "$MOB_IOS_FONT_FILES"
          if ! plutil -extract UIAppFonts json -o /dev/null "$APP/Info.plist" 2>/dev/null; then
              plutil -insert UIAppFonts -array "$APP/Info.plist"
          fi
          while read -r NAME_B64; do
              if [ -n "$NAME_B64" ]; then
                  plutil -insert UIAppFonts -string "$(printf '%s' "$NAME_B64" | base64 --decode)" \
                      -append "$APP/Info.plist"
              fi
          done <<< "$MOB_IOS_UI_APP_FONTS"
          echo "  bundled $FONT_COUNT font(s) + UIAppFonts"
      fi

      # Apple's App Store validator requires MinimumOSVersion and DTPlatformName
      # in the bundle Info.plist (codes 90065/90507/90530). Both are derived
      # from the build target — set them defensively here so any app gets
      # them right without needing to remember to add them by hand.
      # `Add` errors if the key already exists; fall through to `Set` for the
      # idempotent case.
      /usr/libexec/PlistBuddy -c "Add :MinimumOSVersion string 17.0" "$APP/Info.plist" 2>/dev/null \
          || /usr/libexec/PlistBuddy -c "Set :MinimumOSVersion 17.0" "$APP/Info.plist"
      /usr/libexec/PlistBuddy -c "Add :DTPlatformName string iphoneos" "$APP/Info.plist" 2>/dev/null \
          || /usr/libexec/PlistBuddy -c "Set :DTPlatformName iphoneos" "$APP/Info.plist"

      # The DT* keys ("Development Tools") record what built the bundle.
      # App Store Connect's validator (error 90534) cross-references
      # DTSDKBuild + DTXcodeBuild against an allow-list of accepted Xcode
      # release versions. Without them the upload is rejected as "built
      # with an unsupported SDK or Xcode version" even when Xcode is current.
      SDK_VERSION=$(xcrun --sdk iphoneos --show-sdk-version)
      SDK_BUILD=$(xcrun --sdk iphoneos --show-sdk-build-version)
      XCODE_RAW=$(xcodebuild -version | head -1 | awk '{print $2}')
      XCODE_BUILD=$(xcodebuild -version | sed -n '2p' | awk '{print $3}')
      XCODE_MAJOR=$(echo "$XCODE_RAW" | cut -d. -f1)
      XCODE_MINOR=$(echo "$XCODE_RAW" | cut -d. -f2)
      [ -z "$XCODE_MINOR" ] && XCODE_MINOR=0
      XCODE_PATCH=$(echo "$XCODE_RAW" | cut -d. -f3)
      [ -z "$XCODE_PATCH" ] && XCODE_PATCH=0
      # DTXcode encoding: e.g. "26.4" → "2640" (major × 1000 + minor × 10 +
      # patch). Same scheme Xcode itself stamps into bundles. Computed via
      # arithmetic so the result is always 4 digits regardless of how the
      # version components were entered.
      # Apple's encoding (per their IPA validator): Xcode 16.0 → 1600,
      # 16.4 → 1640, 26.4 → 2640. Always 4 digits while major is 2-digit.
      DTXCODE=$(( XCODE_MAJOR * 100 + XCODE_MINOR * 10 + XCODE_PATCH ))

      for kv in \
          "DTSDKName=iphoneos${SDK_VERSION}" \
          "DTSDKBuild=${SDK_BUILD}" \
          "DTPlatformVersion=${SDK_VERSION}" \
          "DTPlatformBuild=${SDK_BUILD}" \
          "DTXcode=${DTXCODE}" \
          "DTXcodeBuild=${XCODE_BUILD}" \
          "DTCompiler=com.apple.compilers.llvm.clang.1_0" \
          "BuildMachineOSBuild=$(sw_vers -buildVersion)"; do
          K="${kv%%=*}"
          V="${kv#*=}"
          /usr/libexec/PlistBuddy -c "Add :$K string $V" "$APP/Info.plist" 2>/dev/null \
              || /usr/libexec/PlistBuddy -c "Set :$K $V" "$APP/Info.plist"
      done
      # UIDeviceFamily is required when MinimumOSVersion >= 3.2 (always, in
      # practice). 1 = iPhone, 2 = iPad. Default to iPhone-only for a plist that
      # declares none (an app generated before mob_new declared [1, 2]); an app
      # that sets the key in ios/Info.plist or mob.exs ios_target_devices keeps
      # its value (the `Add` fails and we don't overwrite).
      /usr/libexec/PlistBuddy -c "Add :UIDeviceFamily array" "$APP/Info.plist" 2>/dev/null \
          && /usr/libexec/PlistBuddy -c "Add :UIDeviceFamily:0 integer 1" "$APP/Info.plist"

      # CFBundleSupportedPlatforms: array with one string identifying the
      # platform the binary was built for. "iPhoneOS" for device builds,
      # "iPhoneSimulator" for sim. Apple validator error 90562 if missing.
      /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "$APP/Info.plist" 2>/dev/null \
          && /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string iPhoneOS" "$APP/Info.plist"

      if [ -d "ios/Assets.xcassets/AppIcon.appiconset" ]; then
          ACTOOL_PLIST="$MOB_RELEASE_SCRATCH/actool_partial.plist"
          xcrun actool "${MOB_ASSET_CATALOG:-ios/Assets.xcassets}" \
              --compile "$APP" --platform iphoneos \
              --minimum-deployment-target 17.0 \
              --app-icon AppIcon \
              --output-partial-info-plist "$ACTOOL_PLIST" 2>/dev/null || true
          /usr/libexec/PlistBuddy -c "Merge $ACTOOL_PLIST" "$APP/Info.plist" 2>/dev/null || true
      fi

      # The app's localized resources (ios/<lang>.lproj, e.g. the French usage
      # descriptions in fr.lproj/InfoPlist.strings) and its privacy manifest
      # (ios/PrivacyInfo.xcprivacy), at the bundle's root where iOS and App
      # Store Connect look for them, as the dev build copies them
      # (NativeBuild.copy_bundle_resources!/1).
      for LPROJ in ios/*.lproj; do
          if [ -d "$LPROJ" ]; then cp -RL "$LPROJ" "$APP/"; fi
      done
      if [ -f ios/PrivacyInfo.xcprivacy ]; then
          cp ios/PrivacyInfo.xcprivacy "$APP/"
      fi

      echo "=== Bundling OTP runtime (no EPMD binary path) ==="
      OTP_BUNDLE="$APP/otp"
      mkdir -p "$OTP_BUNDLE"
      rsync -a --delete "$OTP_ROOT/lib/"      "$OTP_BUNDLE/lib/"
      rsync -a --delete "$OTP_ROOT/releases/" "$OTP_BUNDLE/releases/"
      rsync -a --delete "$OTP_ROOT/$APP_MODULE/" "$OTP_BUNDLE/$APP_MODULE/"
      for f in "$OTP_ROOT"/*.png "$OTP_ROOT"/*.jpg; do
          [ -f "$f" ] && cp "$f" "$OTP_BUNDLE/"
      done
      mkdir -p "$OTP_BUNDLE/$ERTS_VSN/bin"

      # ── App Store bundle policy: ONE Mach-O per .app, no .so/.a/standalone ──
      # Apple's validator rejects the bundle if it contains any of:
      #   - dynamic loadable libraries (.so files for NIFs/drivers)
      #   - static archives (.a — these are linked into the main binary at
      #     build time, but copying them into the bundle is still rejected)
      #   - standalone executable files (erl_call, memsup, beam.smp, etc.)
      # Strip them all from the bundled OTP tree. The static archives are
      # already linked into $APP_NAME (the main Mach-O); the .so files
      # belong to OTP libs the app doesn't actually use (megaco,
      # runtime_tools, asn1's dynamic variant).
      # ── Apple-policy strips (always on; not optional for App Store) ──
      # Apple's validator rejects bundles containing .so/.a (frameworks must
      # use .framework), priv/bin executables, or extra binaries in erts-*/bin.
      # The BEAM is static-linked into the main Mach-O so these are
      # unreachable from runtime anyway. NOT gated on MOB_SLIM — even
      # `--no-slim` builds need to pass App Store validation.
      echo "=== Stripping App-Store-disallowed binaries (always on) ==="
      find "$OTP_BUNDLE" -type f \( -name "*.so" -o -name "*.a" \) -delete
      find "$OTP_BUNDLE" -path "*/priv/bin/*" -type f -delete
      find "$OTP_BUNDLE/$ERTS_VSN/bin" -type f -delete 2>/dev/null || true
      # Standalone executables inside OTP libs (e.g. erl_interface/bin/erl_call)
      # are also rejected by App Store validation (90171) and can't exec on iOS
      # anyway. Remove every lib/*/bin/* executable while keeping the libs'
      # .beam/.app — so a --no-slim full-OTP bundle (needed for runtime Mix.install)
      # still passes Apple's "no standalone executables" rule.
      find "$OTP_BUNDLE/lib" -path "*/bin/*" -type f -delete 2>/dev/null || true

      # ── Slim strips (gated; opt out with `mix mob.release --no-slim`) ──
      # Each step echoes a tagged header AND the bundle size delta so a
      # broken build can be traced to a specific step. The grep-friendly tag
      # `[SLIM:<step>]` is what the docs walkthrough searches for.
      if [ "${MOB_SLIM:-1}" = "1" ]; then
          # Helper to log size delta around a step. Bash function so each
          # step's size delta is visible in the build log without bespoke code.
          slim_step() {
              local label=$1
              local before=$(du -sk "$OTP_BUNDLE" 2>/dev/null | awk '{print $1}')
              shift
              "$@"
              local after=$(du -sk "$OTP_BUNDLE" 2>/dev/null | awk '{print $1}')
              local delta=$((before - after))
              printf "[SLIM:%s] %s KB → %s KB  (-%s KB)\n" "$label" "$before" "$after" "$delta"
          }

          echo "=== Slim strip pass ==="

          slim_step prefix_libs bash -c '
              # Note: compiler intentionally kept — Ecto.Migrator compiles
              # .exs migration files at runtime via Code.compile_file, which
              # requires the :compiler OTP app. Stripping it lands a
              # `{:badmatch, {:error, :enoent, :"compiler.app"}}` deep in
              # application_controller during app boot, so the BEAM never
              # reaches the first screen.
              # The names come from release.ex (MobDev.OtpReleaseLibs, the
              # list `mix mob.security_scan` uses too): the iOS default list
              # minus every lib the app needs, since starting an app whose
              # .app lists a missing lib fails on the device.
              for prefix in ${MOB_SLIM_STRIP_LIBS:-}; do
                  rm -rf "'"$OTP_BUNDLE"'/lib/$prefix-"*
              done
          '

          slim_step foreign_apps bash -c '
              for prefix in toy_ test_ mob_test scratch_; do
                  rm -rf "'"$OTP_BUNDLE"'/lib/$prefix"*-*
              done
          '

          slim_step dedup_versions bash -c '
              set +e
              cd "'"$OTP_BUNDLE"'/lib"
              for name in $(ls -1 2>/dev/null | sed "s/-[0-9].*$//" | sort -u); do
                  versions=$(ls -1d "${name}"-[0-9]* 2>/dev/null | sort -V)
                  [ -z "$versions" ] && continue
                  count=$(printf "%s\n" "$versions" | wc -l | tr -d " ")
                  if [ "$count" -gt 1 ]; then
                      latest=$(printf "%s\n" "$versions" | tail -1)
                      for v in $versions; do
                          [ "$v" != "$latest" ] && rm -rf "$v"
                      done
                  fi
              done
          '

          slim_step src_and_headers find "$OTP_BUNDLE" -type d \( -name src -o -name include \) -prune -exec rm -rf {} +

          slim_step beam_chunks erl -noinput -boot start_clean -eval "
            case beam_lib:strip_release(\"$OTP_BUNDLE\") of
              {ok, _} -> erlang:halt(0);
              {error, beam_lib, R} ->
                io:format(standard_error, \"  strip_release error: ~p~n\", [R]),
                erlang:halt(1)
            end."
      else
          echo "[SLIM:skipped] MOB_SLIM=0 — keeping full OTP runtime"
      fi

      echo "  $(find "$OTP_BUNDLE" -type f | wc -l | tr -d ' ') files in bundle after strip"

      # Strip non-global symbols from the main Mach-O — slim only.
      # MUST happen before codesigning since strip rewrites the file.
      if [ "${MOB_SLIM:-1}" = "1" ]; then
          echo "=== Stripping non-global symbols from main binary ==="
          SIZE_BEFORE_STRIP=$(stat -f%z "$APP/$APP_NAME")
          xcrun strip -x "$APP/$APP_NAME"
          SIZE_AFTER_STRIP=$(stat -f%z "$APP/$APP_NAME")
          echo "  $APP_NAME: $((SIZE_BEFORE_STRIP / 1024)) KB → $((SIZE_AFTER_STRIP / 1024)) KB"
      fi

      echo "=== Embedding App Store provisioning profile ==="
      PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
      PROFILE="$PROFILE_DIR/${PROFILE_UUID}.mobileprovision"
      if [ ! -f "$PROFILE" ]; then
          PROFILE="$HOME/Library/MobileDevice/Provisioning Profiles/${PROFILE_UUID}.mobileprovision"
      fi
      if [ ! -f "$PROFILE" ]; then
          echo "ERROR: Provisioning profile $PROFILE_UUID not found."
          exit 1
      fi
      cp "$PROFILE" "$APP/embedded.mobileprovision"

      echo "=== Code signing (distribution, no get-task-allow) ==="
      # Push needs aps-environment in the binary's signing entitlements; the
      # profile granting it is not enough. Copy the App Store profile's value
      # (production when the App ID has Push) so APNs hands out a token
      # (MOB-612). Without the grant the key stays out, as before.
      APS_ENV=""
      PROFILE_PLIST="$BUILD_DIR/mob_release_profile.plist"
      if security cms -D -i "$APP/embedded.mobileprovision" -o "$PROFILE_PLIST" >/dev/null 2>&1; then
          APS_ENV=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:aps-environment" "$PROFILE_PLIST" 2>/dev/null || true)
      fi
      rm -f "$PROFILE_PLIST"
      ENTITLEMENTS_FILE="$BUILD_DIR/mob_release.entitlements"
      """ <>
      release_entitlements_sh() <>
      ~S"""
      codesign --force --sign "$SIGN_IDENTITY" \
          --entitlements "$ENTITLEMENTS_FILE" \
          --timestamp \
          --options runtime \
          "$APP"

      echo "=== Verifying signature ==="
      codesign --verify --deep --strict --verbose=2 "$APP"

      echo "=== Packaging IPA ==="
      # `ditto -c -k --keepParent` (rather than plain `zip -r`) preserves
      # symlinks and bundle structure that App Store Connect's validator
      # checks (error code 90071: "CodeResources must be a symbolic link").
      # Skip --sequesterRsrc — that's for macOS resource forks, not iOS;
      # adding it injects a __MACOSX/ sidecar tree that confuses the
      # validator.
      # cp -RP preserves symlinks (plain cp -R follows them and turns them
      # into regular files, which would defeat the whole exercise).
      IPA_STAGE="$MOB_RELEASE_SCRATCH/ipa"
      mkdir -p "$IPA_STAGE/Payload"
      cp -RP "$APP" "$IPA_STAGE/Payload/"
      # `dot_clean` removes the macOS AppleDouble (`._<file>`) sidecars
      # that get created when `cp` preserves extended attributes across
      # filesystems. Apple's validator can flag these.
      dot_clean -m "$IPA_STAGE/Payload" 2>/dev/null || true
      find "$IPA_STAGE/Payload" -name '._*' -delete 2>/dev/null || true
      IPA_PATH="$OUTPUT_DIR/$APP_NAME.ipa"
      rm -f "$IPA_PATH"
      # --norsrc / --noextattr / --noqtn: don't preserve resource forks,
      # extended attributes, or quarantine flags. Without these, ditto
      # creates `._<file>` AppleDouble sidecars inside the IPA for any
      # source file that happens to have an xattr (the OTP cross-build
      # leaves a bunch of these on the cached output). Apple's validator
      # generally tolerates them but the IPA is cleaner without.
      (cd "$IPA_STAGE" && ditto -c -k --norsrc --noextattr --noqtn --keepParent Payload "$IPA_PATH")

      echo "=== Done: $IPA_PATH ($(du -h "$IPA_PATH" | cut -f1)) ==="
      """
  end

  @doc false
  # The part of `release_device.sh` that writes the distribution signing
  # entitlements to `$ENTITLEMENTS_FILE` from `$TEAM_ID`, `$BUNDLE_ID` and
  # `$APS_ENV` (the App Store profile's aps-environment, empty when it grants
  # none; anything but production/development is dropped), and warns when
  # ios/*.entitlements declares push the profile doesn't grant. Public so a
  # test can run it on its own.
  @spec release_entitlements_sh() :: String.t()
  def release_entitlements_sh do
    ~S"""
    case "$APS_ENV" in
        production|development) ;;
        *) APS_ENV="" ;;
    esac
    if [ -n "$APS_ENV" ]; then
        echo "  aps-environment: $APS_ENV (granted by the App Store profile)"
    elif grep -qs "aps-environment" ios/*.entitlements; then
        echo "WARNING: ios/*.entitlements declares aps-environment but the App Store profile"
        echo "         does not grant it: push will not work in this build. Enable Push"
        echo "         Notifications on the App ID, then regenerate the App Store profile."
    fi
    APS_ENTRY=""
    if [ -n "$APS_ENV" ]; then
        APS_ENTRY="    <key>aps-environment</key>
        <string>${APS_ENV}</string>"
    fi
    cat > "$ENTITLEMENTS_FILE" << ENTEOF
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>application-identifier</key>
        <string>${TEAM_ID}.${BUNDLE_ID}</string>
        <key>com.apple.developer.team-identifier</key>
        <string>${TEAM_ID}</string>
        <key>beta-reports-active</key>
        <true/>
    ${APS_ENTRY}
    </dict>
    </plist>
    ENTEOF
    """
  end

  @doc false
  # The part of `release_device.sh` that picks where the build's scratch goes:
  # the objects, the linked binary, the `.app` before packaging, the exqlite
  # objects, actool's partial plist and the IPA staging dir. None of it is read
  # after the `.ipa` lands in `$OUTPUT_DIR`. `build_ipa/1` passes a directory
  # from `MobDev.NativeBuild.with_temp_build_dir/2` as `MOB_RELEASE_BUILD_DIR`
  # and removes it on every exit path; a direct run of the script makes one
  # under `$TMPDIR` (bare macOS `mktemp -d` ignores TMPDIR) and removes it on
  # exit, success or failure (MOB-425). Public so a test can run it on its own.
  @spec release_scratch_sh() :: String.t()
  def release_scratch_sh do
    ~S"""
    if [ -n "${MOB_RELEASE_BUILD_DIR:-}" ]; then
        MOB_RELEASE_SCRATCH="$MOB_RELEASE_BUILD_DIR"
    else
        MOB_RELEASE_SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/mob_release.XXXXXX")
        trap 'rm -rf "$MOB_RELEASE_SCRATCH"' EXIT
    fi
    BUILD_DIR="$MOB_RELEASE_SCRATCH/build"
    mkdir -p "$BUILD_DIR"
    """
  end
end
