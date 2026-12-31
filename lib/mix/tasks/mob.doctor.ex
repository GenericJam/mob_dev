defmodule Mix.Tasks.Mob.Doctor do
  use Mix.Task

  alias MobDev.NdkVersion
  alias MobDev.Toolchain

  @shortdoc "Check your environment for common Mob setup issues"

  @moduledoc """
  Checks your environment, project configuration, OTP caches, and connected
  devices, reporting any issues with specific fix instructions.

  Run this first when something isn't working:

      mix mob.doctor

  ## What it checks

    1. **Tools**   — adb, xcrun (macOS), Java, Android SDK, iOS build tools
    2. **Project** — mob.exs present, required keys set, paths valid, iOS
       Info.plist ready for iPad and Split View (warning only), `url_schemes`
       valid
    3. **Build**   — Elixir deps fetched, project compiled, native build tools present,
       installed plugins that ship NIFs but aren't activated, Android
       `targetSdk` against Google Play's requirement
    4. **OTP cache** — pre-built runtimes downloaded and structurally valid
    5. **Devices** — authorized Android devices and booted iOS simulators

  Exits non-zero if any required checks fail, so it can be used in scripts.
  """

  @impl Mix.Task
  def run(_args) do
    IO.puts("")
    IO.puts("#{ansi(:cyan)}=== Mob Doctor ===#{ansi(:reset)}")

    issues = []
    issues = issues ++ section("Tools", check_tools())
    issues = issues ++ section("Project", check_project())
    issues = issues ++ section("Build", check_build())
    issues = issues ++ section("OTP Cache", check_otp_cache())
    issues = issues ++ section("Devices", check_devices())

    IO.puts("")

    failures = Enum.count(issues, &(&1 == :fail))
    warnings = Enum.count(issues, &(&1 == :warn))

    cond do
      failures > 0 ->
        warn_str =
          if warnings > 0,
            do: ", #{ansi(:yellow)}#{warnings} warning(s)#{ansi(:reset)}",
            else: ""

        IO.puts(
          "#{ansi(:red)}#{failures} failure(s)#{ansi(:reset)}#{warn_str}" <>
            " — fix the issues above and re-run #{ansi(:cyan)}mix mob.doctor#{ansi(:reset)}."
        )

        Mix.raise("mob.doctor: #{failures} check(s) failed")

      warnings > 0 ->
        IO.puts(
          "#{ansi(:yellow)}#{warnings} warning(s)#{ansi(:reset)}" <>
            " — optional items above may limit some features."
        )

      true ->
        IO.puts("#{ansi(:green)}All checks passed.#{ansi(:reset)}")
    end
  end

  # ── Sections ─────────────────────────────────────────────────────────────────

  # Prints a titled section and returns list of :ok | :warn | :fail atoms.
  defp section(title, checks) do
    IO.puts("\n#{ansi(:bright)}#{title}#{ansi(:reset)}")

    Enum.map(checks, fn {level, label, detail, fix} ->
      print_check(level, label, detail, fix)
      level
    end)
  end

  # ── Tool checks ──────────────────────────────────────────────────────────────

  defp check_tools do
    List.flatten([
      check_version_manager(),
      check_elixir_versions(),
      check_epmd(),
      check_adb(),
      check_xcrun(),
      check_zig(),
      if(has_android_project?(), do: check_android_build_tools(), else: []),
      if(has_ios_project?() and macos?(), do: check_ios_build_tools(), else: []),
      check_optional(
        "ideviceinfo",
        :warn,
        "optional — needed for iOS physical device battery benchmarks",
        "brew install libimobiledevice"
      )
    ])
  end

  defp check_version_manager do
    cond do
      path = System.find_executable("mise") ->
        {:ok, "version manager", "mise (#{path})", nil}

      path = System.find_executable("asdf") ->
        {:ok, "version manager", "asdf (#{path})", nil}

      true ->
        {:warn, "version manager", "neither mise nor asdf detected",
         "Mob requires specific Elixir and OTP versions that must match the\n" <>
           "      device runtime. A version manager installs the exact toolchain\n" <>
           "      from your project's .tool-versions file — no manual juggling.\n" <>
           "\n" <>
           "      mise is the modern standard in the Elixir community (fast, cross-platform):\n" <>
           "        brew install mise            https://mise.jdx.dev\n" <>
           "\n" <>
           "      asdf is the established option if you already use it:\n" <>
           "        brew install asdf            https://asdf-vm.com\n" <>
           "\n" <>
           "      After installing, run:  mise install  or  asdf install"}
    end
  end

  defp check_epmd do
    case System.find_executable("epmd") do
      nil ->
        {:fail, "epmd", "not found in PATH — required for Erlang distribution (mix mob.connect)",
         "Ensure OTP's bin directory is in PATH. On Nix: add epmd to your shell environment."}

      path ->
        # Check if it's reachable by attempting a names query
        case System.cmd("epmd", ["-names"], stderr_to_stdout: true) do
          {_, 0} ->
            {:ok, "epmd", path, nil}

          {_, _} ->
            {:warn, "epmd",
             "#{path} found but not running — mix mob.connect will attempt to start it",
             "Run `epmd -daemon` if mob.connect fails to start distribution"}
        end
    end
  end

  # The phone runs the build machine's Elixir standard library (`mix
  # mob.install` copies `:code.lib_dir(:elixir)` into the app) on the device
  # runtime's OTP, so the build machine's Elixir must officially support that
  # OTP major. First Elixir supporting each OTP major the runtime has used:
  # https://hexdocs.pm/elixir/compatibility-and-deprecations.html
  @first_elixir_for_otp %{29 => "1.20.0"}
  # Elixir 1.20 (the floor above) itself requires OTP 27 or later.
  @min_otp 27

  defp check_elixir_versions do
    device_otp = MobDev.OtpDownloader.otp_major()

    [
      __elixir_check_result__(System.version(), device_otp),
      __otp_check_result__(:erlang.system_info(:otp_release) |> to_string(), device_otp),
      check_hex()
    ]
  end

  @doc false
  # The oldest Elixir that officially supports the device runtime's OTP major.
  @spec __min_elixir__(pos_integer()) :: String.t()
  def __min_elixir__(device_otp), do: Map.fetch!(@first_elixir_for_otp, device_otp)

  @doc false
  @spec __elixir_check_result__(String.t(), pos_integer()) ::
          {:ok | :fail, String.t(), String.t(), String.t() | nil}
  def __elixir_check_result__(vsn, device_otp) do
    min = __min_elixir__(device_otp)

    if Version.compare(vsn, min) == :lt do
      {:fail, "Elixir",
       "#{vsn} does not support OTP #{device_otp}, the device runtime's OTP — " <>
         "mix mob.install ships this Elixir's standard library onto the phone, " <>
         "so mob requires Elixir #{min} or later", elixir_upgrade_hint(device_otp)}
    else
      {:ok, "Elixir", vsn, nil}
    end
  end

  @doc false
  @spec __otp_check_result__(String.t(), pos_integer()) ::
          {:ok | :warn | :fail, String.t(), String.t(), String.t() | nil}
  def __otp_check_result__(otp, device_otp) do
    n = String.to_integer(otp)

    cond do
      n < @min_otp ->
        {:fail, "OTP", "#{otp} — OTP #{@min_otp} or later required",
         elixir_upgrade_hint(device_otp)}

      n < device_otp ->
        {:warn, "OTP", "#{otp} — OTP #{device_otp} recommended to match the device runtime",
         elixir_upgrade_hint(device_otp)}

      true ->
        erts = :erlang.system_info(:version) |> to_string()
        {:ok, "OTP", "#{otp} (ERTS #{erts})", nil}
    end
  end

  defp check_hex do
    vsn =
      case Application.load(:hex) do
        :ok -> Application.spec(:hex, :vsn) |> to_string()
        {:error, {:already_loaded, _}} -> Application.spec(:hex, :vsn) |> to_string()
        {:error, _} -> nil
      end

    cond do
      is_nil(vsn) ->
        {:fail, "Hex", "not installed — required to fetch and manage dependencies",
         "mix local.hex"}

      Version.compare(vsn, "2.0.0") == :lt ->
        {:warn, "Hex", "#{vsn} — version 2.0 or later recommended", "mix local.hex --force"}

      true ->
        {:ok, "Hex", vsn, nil}
    end
  end

  defp elixir_upgrade_hint(device_otp) do
    %Version{major: major, minor: minor} = Version.parse!(__min_elixir__(device_otp))

    "Install Elixir #{major}.#{minor} or later, on OTP #{device_otp} to match the phone:\n" <>
      "      mise use elixir@#{major}.#{minor} erlang@#{device_otp}   # mise\n" <>
      "      asdf install elixir latest    # asdf\n" <>
      "      brew upgrade elixir           # Homebrew\n" <>
      "      https://elixir-lang.org/install.html"
  end

  defp check_adb do
    case System.find_executable("adb") do
      nil ->
        {:fail, "adb", "required to deploy to Android devices and emulators",
         "Install Android SDK Platform Tools:\n" <>
           "      https://developer.android.com/tools/releases/platform-tools\n" <>
           if(macos?(),
             do: "      or: brew install --cask android-platform-tools",
             else: "      or: sudo apt install adb"
           )}

      path ->
        {:ok, "adb", path, nil}
    end
  end

  defp check_zig do
    Toolchain.zig_status()
    |> __zig_check_result__()
  end

  @doc false
  @spec __zig_install_fix__() :: String.t()
  def __zig_install_fix__, do: Toolchain.zig_install_instructions()

  @doc false
  @spec __zig_check_result__(Toolchain.zig_status()) ::
          {:ok | :warn | :fail, String.t(), String.t(), String.t() | nil}
  def __zig_check_result__(:missing) do
    {:warn, "zig",
     "not on PATH — required as the C cross-compile driver from Phase 1 of the build-system migration",
     __zig_install_fix__()}
  end

  def __zig_check_result__({:ok, version}), do: {:ok, "zig", version, nil}

  def __zig_check_result__({:version_mismatch, actual}) do
    {:fail, "zig",
     "version #{actual} found; Mob requires exactly #{Toolchain.required_zig_version()}",
     __zig_install_fix__()}
  end

  def __zig_check_result__({:version_command_failed, output, exit_status}) do
    {:fail, "zig", "`zig version` exited #{exit_status}: #{output}", __zig_install_fix__()}
  end

  defp check_xcrun do
    if macos?() do
      case System.find_executable("xcrun") do
        nil ->
          {:fail, "xcrun", "required to build and run iOS simulator apps",
           "Install Xcode command-line tools:\n      xcode-select --install"}

        _ ->
          __xcode_checks__(Toolchain.xcode_probe(), ios_build_files_without_sdk_defines())
      end
    else
      {:ok, "xcrun", "skipped (not macOS)", nil}
    end
  end

  @min_xcode_major 15

  # Rows for the selected Xcode (DEVELOPER_DIR, else `xcode-select -s`), its
  # iOS SDK and iPhone Duo readiness (MOB-201). Only an Xcode older than 15
  # fails; anything that just limits Duo support is a warning.
  # `stale_build_files`: the project's iOS build files that don't take the SDK
  # defines, so its build compiles mob's Duo code out whatever the SDK.
  @doc false
  @spec __xcode_checks__(Toolchain.xcode_probe(), [String.t()]) :: [
          {:ok | :warn | :fail, String.t(), String.t(), String.t() | nil}
        ]
  def __xcode_checks__(
        %{xcodebuild: xcodebuild, ios_sdk: ios_sdk, developer_dir: developer_dir},
        stale_build_files \\ []
      ) do
    {xcode_row, xcode_version} = xcode_row(xcodebuild, developer_dir)
    {sdk_row, sdk_version} = ios_sdk_row(ios_sdk, elem(xcodebuild, 1) == 0)

    [xcode_row, sdk_row | duo_row(xcode_version, sdk_version, stale_build_files)]
  end

  defp xcode_row({out, 0}, developer_dir) do
    case Toolchain.parse_xcodebuild_version(out) do
      {:ok, %{version: {major, _, _} = version}} when major < @min_xcode_major ->
        {{:fail, "Xcode",
          "Xcode #{Toolchain.format_version(version)} found — Xcode #{@min_xcode_major} or later required",
          "Update Xcode from the App Store or developer.apple.com"}, version}

      {:ok, xcode} ->
        {{:ok, "Xcode", xcode_detail(xcode, developer_dir), nil}, xcode.version}

      :error ->
        {{:warn, "Xcode", "could not parse `xcodebuild -version`: #{first_line(out)}", nil}, nil}
    end
  end

  defp xcode_row({out, _}, _developer_dir) do
    {{:warn, "Xcode", "xcodebuild -version failed: #{first_line(out)}",
      "Install Xcode and select it:\n  sudo xcode-select -s /Applications/Xcode.app"}, nil}
  end

  defp xcode_detail(xcode, developer_dir) do
    app = developer_dir && String.replace_suffix(developer_dir, "/Contents/Developer", "")
    beta? = xcode.beta? or (app != nil and Toolchain.beta?(app))

    Enum.join(
      [
        Toolchain.format_version(xcode.version),
        beta? && "beta",
        xcode.build && "(#{xcode.build})",
        app && "— #{app}"
      ]
      |> Enum.filter(& &1),
      " "
    )
  end

  defp ios_sdk_row({out, 0}, _xcodebuild_ok?) do
    case Toolchain.parse_sdk_version(out) do
      {:ok, version} -> {{:ok, "iOS SDK", Toolchain.format_version(version), nil}, version}
      :error -> {{:warn, "iOS SDK", "could not parse SDK version: #{first_line(out)}", nil}, nil}
    end
  end

  # `-downloadPlatform` needs a working xcodebuild; when it failed (no Xcode, or
  # only the Command Line Tools selected) the Xcode row's fix comes first.
  defp ios_sdk_row({out, _}, xcodebuild_ok?) do
    fix =
      if xcodebuild_ok?,
        do: "Install the iOS platform for the selected Xcode:\n  xcodebuild -downloadPlatform iOS"

    {{:warn, "iOS SDK", "not found (#{first_line(out)})", fix}, nil}
  end

  defp duo_row(nil, nil, _stale_build_files), do: []

  defp duo_row(xcode_version, sdk_version, stale_build_files) do
    min = Toolchain.format_version(Toolchain.duo_min_version())

    versions = [{"Xcode", xcode_version}, {"iOS SDK", sdk_version}]
    {known, unknown} = Enum.split_with(versions, fn {_, v} -> v != nil end)

    found =
      Enum.map_join(known, ", ", fn {name, v} -> "#{name} #{Toolchain.format_version(v)}" end)

    cond do
      Toolchain.duo_supported?(xcode_version, sdk_version) and stale_build_files != [] ->
        [
          {:warn, "iPhone Duo",
           "compiled out (#{found}) — #{Enum.join(stale_build_files, " and ")} " <>
             "#{if match?([_], stale_build_files), do: "doesn't", else: "don't"} take the " <>
             "ios_sdk_defines option, so builds don't define #{Toolchain.duo_sdk_define()}",
           "Port the ios_sdk_defines option (see the iOS SDK defines rows under Build)."}
        ]

      Toolchain.duo_supported?(xcode_version, sdk_version) ->
        [
          {:ok, "iPhone Duo",
           "supported (#{found}) — builds define #{Toolchain.duo_sdk_define()}", nil}
        ]

      Enum.all?(known, fn {_, v} -> v >= Toolchain.duo_min_version() end) ->
        unread = Enum.map_join(unknown, " and ", &elem(&1, 0))

        [
          {:warn, "iPhone Duo", "unconfirmed — #{unread} version unreadable (selected: #{found})",
           nil}
        ]

      true ->
        [
          {:warn, "iPhone Duo", "unsupported (needs Xcode #{min}+) — selected: #{found}",
           "Builds still work, with mob's iPhone Duo code (#{Toolchain.duo_sdk_define()}) compiled\n" <>
             "out; it needs Xcode #{min}. Install it and select it\n" <>
             "(use the path you installed it at):\n" <>
             "  sudo xcode-select -s /Applications/Xcode-#{min}.app\n" <>
             "or for one shell:\n" <>
             "  export DEVELOPER_DIR=/Applications/Xcode-#{min}.app/Contents/Developer"}
        ]
    end
  end

  defp first_line(out) do
    out |> String.trim() |> String.split("\n", parts: 2) |> List.first()
  end

  @min_jdk 17

  defp check_android_build_tools do
    [
      case System.find_executable("java") do
        nil ->
          {:fail, "java", "required by Gradle to build the Android APK",
           "Install a JDK:\n      macOS:          brew install --cask temurin\n      Ubuntu/Debian:  sudo apt install openjdk-21-jdk\n      Arch:           sudo pacman -S jdk21-openjdk\n      Fedora:         sudo dnf install java-21-openjdk\n      or install Android Studio which bundles a JDK"}

        path ->
          case System.cmd(path, ["-version"], stderr_to_stdout: true) do
            {out, _} ->
              version_line = out |> String.split("\n") |> List.first() |> String.trim()

              major =
                case Regex.run(Regex.compile!("version \"(\\d+)"), version_line,
                       capture: :all_but_first
                     ) do
                  [v] -> String.to_integer(v)
                  _ -> 0
                end

              cond do
                major > 0 and major < @min_jdk ->
                  {:fail, "java",
                   "JDK #{major} found — JDK #{@min_jdk}+ required by the Android Gradle Plugin",
                   "Install a supported JDK:\n      #{java_install_hint()}"}

                major > 21 ->
                  {:warn, "java", "#{version_line} — JDK #{major} detected",
                   "Mob's Android builds are tested on JDK 17 (pinned in .tool-versions) through 21. JDK #{major} may cause Kotlin compilation errors.\n      Switch to JDK 17 or 21:\n        macOS:          brew install --cask temurin@21 && export JAVA_HOME=$(/usr/libexec/java_home -v 21)\n        Ubuntu/Debian:  sudo apt install openjdk-21-jdk && sudo update-alternatives --config java\n        Arch:           sudo pacman -S jdk21-openjdk && sudo archlinux-java set java-21-openjdk\n        Fedora:         sudo dnf install java-21-openjdk && sudo alternatives --config java"}

                true ->
                  {:ok, "java", version_line, nil}
              end
          end
      end,
      check_android_sdk(),
      check_android_ndk()
    ] ++ maybe_check_rust_android_targets()
  end

  # If the project builds any Rust NIFs (its own native/*/Cargo.toml, or a
  # crate a dependency ships for a :static_nifs entry), make sure both
  # Android rustup targets are installed. Without these, `cargo build
  # --target=aarch64-linux-android` (or `armv7-linux-androideabi`) fails
  # with "error: toolchain '<x>' is not installed".
  defp maybe_check_rust_android_targets do
    if has_rust_nif?() and System.find_executable("rustup") do
      [check_rust_android_targets()]
    else
      []
    end
  end

  defp has_rust_nif?, do: Path.wildcard("native/*/Cargo.toml") != [] or dep_rust_nif?()

  defp dep_rust_nif? do
    dep_dirs_for = MobDev.NativeBuild.nif_dep_dirs()
    root = File.cwd!()

    Enum.any?(MobDev.NativeBuild.project_nif_user_entries(), fn entry ->
      match?(
        {:rust, _},
        MobDev.NativeBuild.classify_project_nif(entry, root, dep_dirs_for.(entry))
      )
    end)
  end

  defp check_rust_android_targets do
    case System.cmd("rustup", ["target", "list", "--installed"], stderr_to_stdout: true) do
      {out, 0} ->
        installed = String.split(out, "\n", trim: true)

        wanted = ["aarch64-linux-android", "armv7-linux-androideabi"]
        missing = wanted -- installed

        case missing do
          [] ->
            {:ok, "rust android targets", "aarch64 + armv7 ✓", nil}

          _ ->
            {:fail, "rust android targets", "missing: #{Enum.join(missing, ", ")}",
             "Install:\n      rustup target add #{Enum.join(missing, " ")}"}
        end

      {_, _} ->
        {:warn, "rust android targets", "rustup target list failed",
         "Verify rustup is functional: rustup --version"}
    end
  end

  # Validate the Android NDK install matches what mob's bundled OTP runtime
  # was cross-compiled against. The libbeam.a in the OTP tarballs embeds
  # libc++ ABI symbols using a specific inline namespace (NDK 27 = ne180000;
  # NDK 25 = ne140000). An app's libpigeon.so must link against the same
  # namespace or the C++ exception ABI symbols (__cxa_*) come up undefined.
  #
  # Three states surface here, matching the matrix in the side-quest doc:
  #
  #   ✓ recommended NDK installed and used (or override matches it)
  #   ⚠ override active for a non-recommended version
  #   ✗ recommended NDK not installed AND no override
  defp check_android_ndk do
    recommended = NdkVersion.recommended()
    effective = NdkVersion.effective()
    override = NdkVersion.override()

    cond do
      override == :none and effective == recommended and NdkVersion.installed?(recommended) ->
        {:ok, "Android NDK", "#{recommended} (recommended) ✓", nil}

      override == :none and not NdkVersion.installed?(recommended) ->
        installed_hint =
          case NdkVersion.installed_versions() do
            [] -> "No NDKs installed."
            versions -> "Installed: #{Enum.join(versions, ", ")}."
          end

        {:fail, "Android NDK",
         "#{recommended} not installed (Mob's OTP runtime is built against this NDK).\n      #{installed_hint}",
         "Install with:\n        #{NdkVersion.install_command()}\n      Or via Android Studio → SDK Manager → SDK Tools → NDK (Side by side)\n      → check 27.2.12479018 (or whatever the recommended is, see\n      ~/code/mob_dev/lib/mob_dev/ndk_version.ex `@recommended`)."}

      override != :none ->
        {source, version} = override

        source_label =
          if source == :env, do: "MOB_ANDROID_NDK_VERSION", else: "mob.exs :android_ndk_version"

        installed_label =
          if NdkVersion.installed?(version) do
            "installed"
          else
            "NOT installed"
          end

        # The override case is always a warning (never a fail). The user
        # opted out of the happy path; we just remind them what they took
        # on. They get to debug the link errors themselves.
        msg =
          "override active: building with #{version} via #{source_label} (#{installed_label}). " <>
            "Recommended is #{recommended}. You've opted out of the bundled-OTP libc++ ABI " <>
            "guarantee — mismatched libc++ inline namespaces between your NDK and Mob's libbeam.a " <>
            "surface as `undefined symbol: __cxa_allocate_exception` (or similar) at link time."

        hint =
          "To return to the happy path:\n" <>
            "  - drop `:android_ndk_version` from mob.exs's :mob_dev config\n" <>
            "  - or unset MOB_ANDROID_NDK_VERSION\n" <>
            "Then run mob.doctor again. See ~/code/mob/common_fixes.md for ABI details."

        {:warn, "Android NDK", msg, hint}
    end
  end

  defp java_install_hint do
    if macos?() do
      "brew install --cask temurin\n      or install Android Studio which bundles a JDK"
    else
      "sudo apt install openjdk-21-jdk\n" <>
        "      then: export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64\n" <>
        "      or install Android Studio which bundles a JDK"
    end
  end

  defp check_android_sdk do
    sdk_dir =
      System.get_env("ANDROID_HOME") ||
        System.get_env("ANDROID_SDK_ROOT") ||
        read_local_properties_sdk()

    cond do
      is_binary(sdk_dir) and File.dir?(sdk_dir) ->
        {:ok, "Android SDK", sdk_dir, nil}

      is_binary(sdk_dir) ->
        {:fail, "Android SDK", "ANDROID_HOME/ANDROID_SDK_ROOT points to missing path: #{sdk_dir}",
         "Install Android Studio or set ANDROID_HOME to a valid SDK path"}

      true ->
        default_path =
          if macos?(),
            do: "$HOME/Library/Android/sdk",
            else: "$HOME/Android/Sdk"

        {:warn, "Android SDK",
         "ANDROID_HOME not set and sdk.dir not found in android/local.properties",
         "Set ANDROID_HOME in your shell profile:\n" <>
           "      export ANDROID_HOME=#{default_path}\n" <>
           "      or open the android/ folder in Android Studio (it writes local.properties)"}
    end
  end

  defp read_local_properties_sdk do
    path = Path.join(File.cwd!(), "android/local.properties")

    with {:ok, content} <- File.read(path),
         [_, sdk] <- Regex.run(Regex.compile!("^sdk\\.dir=(.+)$", "m"), content) do
      String.trim(sdk)
    else
      _ -> nil
    end
  end

  defp check_ios_build_tools do
    [
      check_required(
        "python3",
        :fail,
        "required by NativeBuild's iOS pipeline (EPMD source patching for in-process startup)",
        "python3 is included with macOS Xcode command-line tools:\n      xcode-select --install"
      ),
      check_required(
        "rsync",
        :fail,
        "required by NativeBuild's iOS pipeline to sync the OTP runtime to ~/.mob/runtime/ios-sim",
        "rsync is included with macOS — if missing:\n      brew install rsync"
      )
    ]
  end

  defp check_required(cmd, level_if_missing, detail, fix) do
    case System.find_executable(cmd) do
      nil -> {level_if_missing, cmd, detail, fix}
      path -> {:ok, cmd, path, nil}
    end
  end

  defp check_optional(cmd, level_if_missing, detail, fix) do
    check_required(cmd, level_if_missing, detail, fix)
  end

  # ── Project checks ────────────────────────────────────────────────────────────

  defp check_project do
    if File.exists?("mix.exs") do
      __project_checks__()
    else
      [{:warn, "project", "not in a Mix project directory — skipping project checks", nil}]
    end
  end

  @doc false
  # The Project section's rows for the project in the current directory.
  # Public for testing.
  @spec __project_checks__() :: [tuple()]
  def __project_checks__ do
    mob_exs_check =
      if File.exists?("mob.exs") do
        {:ok, "mob.exs", "found", nil}
      else
        {:fail, "mob.exs", "not found in #{File.cwd!()}", "Run:  mix mob.install"}
      end

    cfg =
      if File.exists?("mob.exs"),
        do: Config.Reader.read!("mob.exs") |> Keyword.get(:mob_dev, []),
        else: []

    List.flatten([
      mob_exs_check,
      check_cfg_path(
        cfg,
        :mob_dir,
        "path to the mob library repo",
        "Run:  mix mob.install\n" <>
          "      or add to mob.exs: config :mob_dev, mob_dir: \"/path/to/mob\""
      ),
      __mob_dir_dep_check__(cfg[:mob_dir], MobDev.MobDirCheck.dep_path()),
      check_bundle_id(cfg),
      check_ios_layout_plist(cfg),
      check_url_schemes(cfg)
    ])
  end

  defp check_cfg_path(cfg, key, description, fix) do
    val = cfg[key]

    cond do
      is_nil(val) ->
        {:fail, to_string(key), "#{description} — not set in mob.exs", fix}

      is_binary(val) and String.contains?(val, "/path/to/") ->
        {:fail, to_string(key), "still has placeholder value: #{val}", fix}

      is_binary(val) and not File.exists?(Path.expand(val)) ->
        {:fail, to_string(key), "path not found: #{val}",
         "Set it in mob.local.exs (gitignored) — the path must exist on this machine"}

      true ->
        {:ok, to_string(key), Path.expand(val), nil}
    end
  end

  @doc false
  # mob_dir must be the :mob dependency, or the native build compiles one mob
  # and ships another's BEAMs (MOB-351); `mix mob.deploy --native` refuses it.
  # Nothing to report when either is unknown. Public for tests.
  @spec __mob_dir_dep_check__(Path.t() | nil, Path.t() | nil) ::
          [] | {:ok | :fail, String.t(), String.t(), String.t() | nil}
  def __mob_dir_dep_check__(mob_dir, dep_path) do
    case MobDev.MobDirCheck.check(mob_dir, dep_path) do
      :ok when is_nil(mob_dir) or is_nil(dep_path) ->
        []

      :ok ->
        {:ok, "mob_dir is the :mob dependency", Path.expand(dep_path), nil}

      {:mismatch, mob_dir, dep_path} ->
        {:fail, "mob_dir is the :mob dependency",
         "mob_dir is #{mob_dir} but the :mob dependency is #{dep_path} — the native " <>
           "build would compile one mob and ship the other's BEAMs" <>
           MobDev.MobDirCheck.nif_note(mob_dir, dep_path),
         MobDev.MobDirCheck.fix(mob_dir, dep_path)}
    end
  end

  defp check_bundle_id(cfg) do
    # `ios_bundle_id` alone is a legitimate configuration — an iOS-only project
    # whose Apple id is the only one it needs. Warning about a missing
    # `bundle_id` there sends the user to add a key nothing reads.
    case cfg[:bundle_id] || cfg[:ios_bundle_id] do
      nil ->
        {:warn, "bundle_id", "not set in mob.exs (only needed for mob.battery_bench)",
         "Add to mob.exs: config :mob_dev, bundle_id: \"com.example.myapp\""}

      id ->
        {:ok, "bundle_id", id, nil}
    end
  end

  # MOB-206: an Info.plist that keeps the app off iPad, pins its orientation or
  # opts out of Split View is a warning, never a failure — an iPhone-only or
  # portrait app is legitimate, and mob.exs records that choice (see
  # MobDev.IosLayoutPlist). Only an invalid mob.exs value fails: the build
  # refuses it.
  defp check_ios_layout_plist(cfg) do
    if has_ios_project?() and File.exists?("ios/Info.plist"),
      do: MobDev.IosLayoutPlist.audit(File.read!("ios/Info.plist"), cfg),
      else: []
  end

  defp check_url_schemes(cfg) do
    manifest = "android/app/src/main/AndroidManifest.xml"
    MobDev.UrlSchemes.audit(cfg, if(File.exists?(manifest), do: File.read!(manifest)))
  end

  # ── Build checks ─────────────────────────────────────────────────────────────

  defp check_build do
    if File.exists?("mix.exs") do
      List.flatten([
        check_deps_fetched(),
        check_compiled(),
        check_driver_tab(),
        check_plugin_build_options(),
        check_exqlite_build_option(),
        check_ios_zig_build_root(),
        check_ios_sdk_defines_option(),
        check_inactive_nif_plugins(),
        check_component_event_jni(),
        check_sheet_dismiss_wire_shape(),
        check_startup_status_hooks(),
        check_gpu_view_surface(),
        check_app_lifecycle_hooks(),
        check_runtime_start(),
        check_kotlin_gradle_plugin(),
        check_target_sdk()
      ])
    else
      []
    end
  end

  # ── Component event JNI ownership (MOB-98) ────────────────────────────────
  #
  # Apps generated before the mob_new fix declare `nativeDeliverComponentEvent`
  # as an `external fun` on MobNativeViewRegistry, but the generated JNI export
  # is `Java_..._MobBridge_nativeDeliverComponentEvent` — JNI resolves a native
  # method by its declaring class, so the mismatch only surfaces as an
  # UnsatisfiedLinkError the first time a real tier-2 native component fires an
  # event. mob_new's template fix doesn't reach already-generated projects (see
  # decisions/2026-08-25-detect-dont-autopatch-native-source.md for why this
  # repo doesn't auto-patch hand-editable native source) — this check exists
  # so it's caught by `mix mob.doctor` instead of a crash on first real
  # interaction.
  defp check_component_event_jni do
    "android/app/src/main/java/**/MobBridge.kt"
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.read(path) do
        {:ok, content} ->
          if __component_event_jni_mismatched__(content) do
            [
              {:warn, "component event JNI (#{path})",
               "declares nativeDeliverComponentEvent as an external fun on " <>
                 "MobNativeViewRegistry, but the generated JNI export is owned by " <>
                 "MobBridge — JNI resolves a native method by its declaring class, so " <>
                 "a real tier-2 native component event throws UnsatisfiedLinkError",
               "Port the fix from a freshly generated app (mix mob.new) or " <>
                 "mob_new's MobBridge.kt.eex: move `external fun " <>
                 "nativeDeliverComponentEvent` onto MobBridge as `@JvmStatic external " <>
                 "fun`, and call it as `MobBridge.nativeDeliverComponentEvent(...)` " <>
                 "from MobNativeViewRegistry."}
            ]
          else
            []
          end

        {:error, _} ->
          []
      end
    end)
  end

  @doc false
  # Pure kernel: true when MobBridge.kt still has the pre-fix declaration
  # (bare `external fun`, no `@JvmStatic`) rather than the corrected one.
  # Public for tests.
  #
  # @JvmStatic and `external fun` may be on the same line or split across
  # two (idiomatic Kotlin puts annotations on their own line) — a plain
  # String.contains? on the one-line form flagged a correctly hand-ported
  # fix as still broken forever, since mix mob.doctor only warns and never
  # re-checks itself. Regex.compile!/1 (runtime), not a ~r// literal — see
  # mob's AGENTS.md pre-empt-failure rule "Compile-time `~r//` literals are
  # unsafe on OTP 28": compile-time ~r// bakes a call to
  # :re.import/1, removed in OTP 28.
  @spec __component_event_jni_mismatched__(String.t()) :: boolean()
  def __component_event_jni_mismatched__(content) do
    fixed = Regex.compile!("@JvmStatic\\s+external\\s+fun\\s+nativeDeliverComponentEvent")

    String.contains?(content, "external fun nativeDeliverComponentEvent") and
      not Regex.match?(fixed, content)
  end

  # ── Android app lifecycle hooks (mob 0.9.6) ───────────────────────────────
  #
  # MainActivity.kt and beam_jni.c are app-owned, so upgrading mob doesn't add
  # the nativeNotifyAppLifecycle → mob_send_app_lifecycle hooks, and Mob.Device
  # :app subscribers silently get nothing. Checked against the mob checkout the
  # build uses, so an app on an older mob isn't told to add a call that won't link.
  defp check_app_lifecycle_hooks do
    mob_dir = if File.exists?("mob.exs"), do: MobDev.NativeBuild.__load_config__()[:mob_dir]

    case MobDev.AppLifecycleHooks.check(File.cwd!(), mob_dir && Path.expand(mob_dir)) do
      :ok ->
        []

      {:missing, files} ->
        [
          {:warn, "Android app lifecycle hooks (#{Enum.join(files, ", ")})",
           MobDev.AppLifecycleHooks.problem(), MobDev.AppLifecycleHooks.fix()}
        ]
    end
  end

  # ── Android runtime start (mob 0.9.49, MOB-638) ───────────────────────────
  #
  # An activity generated before mob_new 0.6.36 starts the BEAM itself rather
  # than through io.mob.plugin.MobRuntime. Checked against the mob checkout the
  # build uses, like the lifecycle hooks above.
  defp check_runtime_start do
    mob_dir = if File.exists?("mob.exs"), do: MobDev.NativeBuild.__load_config__()[:mob_dir]

    case MobDev.RuntimeStart.check(File.cwd!(), mob_dir && Path.expand(mob_dir)) do
      :ok ->
        []

      {:missing, files} ->
        [
          {:warn, "Android runtime start (#{Enum.join(files, ", ")})",
           MobDev.RuntimeStart.problem(), MobDev.RuntimeStart.fix()}
        ]
    end
  end

  # ── Sheet dismissal wire shape (MOB-104) ──────────────────────────────────
  #
  # An app generated before the MOB-104 fix routes sheet dismissal through
  # `MobBridge.nativeSendTap`, delivering `{:tap, tag}`. `Mob.UI.sheet/2`
  # documents `:on_dismiss` as `{:dismiss, tag}` and iOS has always sent that,
  # so a screen written to the documented contract never matches: Mob.Screen
  # forwards the unmatched message to handle_info, which raises
  # FunctionClauseError and kills the screen — or silently drops it with a
  # catch-all, in which case the BEAM never learns the sheet closed and can't
  # re-present it.
  #
  # Worse to diagnose than MOB-98: that one failed loudly with an
  # UnsatisfiedLinkError, while this delivers a plausible-but-wrong message.
  # MobBridge.kt is app-owned and never re-rendered, so mob_new's template fix
  # doesn't reach existing projects (see
  # decisions/2026-08-25-detect-dont-autopatch-native-source.md for why this
  # repo detects rather than auto-patches hand-editable native source).
  defp check_sheet_dismiss_wire_shape do
    "android/app/src/main/java/**/MobBridge.kt"
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.read(path) do
        {:ok, content} ->
          if __sheet_dismiss_wire_shape_stale__(content) do
            [
              {:warn, "sheet dismissal wire shape (#{path})",
               "renders Mob.UI.sheet/2 but has no nativeSendDismiss, so dismissal " <>
                 "goes through nativeSendTap and delivers {:tap, tag}. Screens " <>
                 "written to the documented {:dismiss, tag} contract won't match " <>
                 "it — the screen process dies with FunctionClauseError, or the " <>
                 "dismissal is silently dropped and the sheet can't be re-presented",
               "Port from a freshly generated app (mix mob.new) or mob_new's " <>
                 "templates: add `@JvmStatic external fun nativeSendDismiss(handle: " <>
                 "Int)` to object MobBridge, add the matching " <>
                 "Java_<pkg>_MobBridge_nativeSendDismiss thunk to " <>
                 "android/app/src/main/jni/beam_jni.c calling mob_send_dismiss, and " <>
                 "switch sendDismissOnce to MobBridge.nativeSendDismiss. Requires " <>
                 "mob >= 0.7.31, which exports mob_send_dismiss."}
            ]
          else
            []
          end

        {:error, _} ->
          []
      end
    end)
  end

  @doc false
  # Pure kernel: true when this MobBridge.kt renders sheets but predates the
  # MOB-104 dismissal fix. Public for tests.
  #
  # Gated on the sheet renderer being present at all — an app generated before
  # Mob.UI.sheet/2 existed has no MobSheet and nothing to be wrong about, so
  # flagging it would be noise. `nativeSendDismiss` is matched as a bare
  # substring rather than a declaration shape on purpose: the fix's declaration
  # can be split across lines, and the MOB-98 kernel above already had to be
  # rewritten once because a one-line String.contains? reported a correctly
  # hand-ported fix as broken forever (mix mob.doctor only warns, and never
  # re-checks itself).
  @spec __sheet_dismiss_wire_shape_stale__(String.t()) :: boolean()
  def __sheet_dismiss_wire_shape_stale__(content) do
    renders_sheets = Regex.match?(Regex.compile!("fun\\s+MobSheet\\s*\\("), content)

    renders_sheets and not String.contains?(content, "nativeSendDismiss")
  end

  # ── Startup status hooks (Android) ────────────────────────────────────────────
  #
  # mob's NIF reports boot progress and boot failures through
  # MobBridge.setStartupPhase/setStartupError, looked up by name with
  # signature (Ljava/lang/String;)V. An app generated before mob_new added them
  # has neither, and the NIF skips the calls without a word: a boot that fails
  # (an OTP runtime missing from the APK, say) leaves a blank screen and only a
  # logcat line. MobBridge.kt is app-owned, so this detects rather than patches
  # (decisions/2026-08-25-detect-dont-autopatch-native-source.md).
  defp check_startup_status_hooks do
    "android/app/src/main/java/**/MobBridge.kt"
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      with {:ok, content} <- File.read(path),
           [_ | _] = missing <- __startup_status_hooks_missing__(content) do
        [
          {:warn, "startup status hooks (#{path})",
           "MobBridge has no static #{Enum.join(missing, " / ")}, so mob's " <>
             "#{Enum.map_join(missing, " and ", &startup_hook_role/1)} never " <>
             "reach the screen" <>
             if("setStartupError" in missing,
               do: " — a failed boot shows a blank screen",
               else: ""
             ),
           "Port from a freshly generated app (mix mob.new) or mob_new's " <>
             "templates: add " <>
             Enum.map_join(missing, " and ", &"`@JvmStatic fun #{&1}(value: String)`") <>
             " to object MobBridge, and the StartupStatus composable " <>
             "MainActivity shows while no screen has rendered."}
        ]
      else
        _ -> []
      end
    end)
  end

  defp startup_hook_role("setStartupPhase"), do: "boot progress messages"
  defp startup_hook_role("setStartupError"), do: "boot errors"

  @doc false
  # Pure kernel: the startup-status methods this MobBridge.kt lacks, in the
  # order mob_nif.zig caches them. Public for tests. @JvmStatic is part of the
  # match because the NIF uses GetStaticMethodID, and an object member without
  # it compiles to an instance method the lookup can't find. Whitespace,
  # including @JvmStatic on its own line, is tolerated so a correct hand-port
  # isn't reported as missing forever.
  @spec __startup_status_hooks_missing__(String.t()) :: [String.t()]
  def __startup_status_hooks_missing__(content) do
    Enum.reject(~w(setStartupPhase setStartupError), fn name ->
      Regex.match?(Regex.compile!("@JvmStatic\\s+(?:public\\s+)?fun\\s+#{name}\\s*\\("), content)
    end)
  end

  # ── GpuView on a SurfaceView (MOB-559) ────────────────────────────────────
  #
  # Apps generated before mob_new's MOB-559 fix render Mob.UI.gpu_view through
  # a GLSurfaceView. A SurfaceView switches the whole window to a translucent
  # format and clears a hole in it for its GL layer; under Compose's
  # AndroidView that clear also wiped whatever the window had drawn before
  # the view, so the screen showed the GL rectangle and lost the rest (black
  # on a moto g power, Android 11, and a moto e, Android 10; the elements
  # above the view missing on an API 29 emulator). MobBridge.kt is app-owned,
  # so this detects rather than patches
  # (decisions/2026-08-25-detect-dont-autopatch-native-source.md).
  defp check_gpu_view_surface do
    "android/app/src/main/java/**/MobBridge.kt"
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.read(path) do
        {:ok, content} ->
          if __gpu_view_on_surface_view__(content) do
            [
              {:warn, "gpu_view surface (#{path})",
               "renders Mob.UI.gpu_view through a GLSurfaceView. On Android 10 " <>
                 "and 11 a screen with a gpu_view can lose everything drawn before " <>
                 "the view, leaving the window black around the GL rectangle",
               "Port from a freshly generated app (mix mob.new) or mob_new's " <>
                 "MobBridge.kt.eex: replace MobGpuSurfaceView and MobGpuRenderer " <>
                 "with MobGpuTextureView, MobGpuRenderThread and MobGpuRenderer, " <>
                 "construct MobGpuTextureView in MobGpuView's AndroidView factory, " <>
                 "swap the android.opengl.GLSurfaceView import for EGL14, " <>
                 "EGLConfig, EGLExt, SurfaceTexture, Handler, HandlerThread and " <>
                 "TextureView, and remove the javax.microedition.khronos EGLConfig " <>
                 "and GL10 imports (the two EGLConfig imports conflict)."}
            ]
          else
            []
          end

        {:error, _} ->
          []
      end
    end)
  end

  @doc false
  # Pure kernel: true when this MobBridge.kt still has the pre-fix gpu_view
  # class, MobGpuSurfaceView, which every mob_new template before MOB-559
  # generated. Public for tests. Keyed on that class declaration rather than
  # on GLSurfaceView, so a fixed bridge whose comments name GLSurfaceView, or
  # an app's own unrelated GLSurfaceView, isn't flagged.
  @spec __gpu_view_on_surface_view__(String.t()) :: boolean()
  def __gpu_view_on_surface_view__(content) do
    Regex.match?(Regex.compile!("class\\s+MobGpuSurfaceView\\b"), content)
  end

  # ── Kotlin Gradle plugin CVE-2026-53914 (MOB-497) ─────────────────────────
  #
  # KGP before 2.4.20 deserializes build-cache metadata unsafely
  # (GHSA-r937-wjx7-w2jp), so a poisoned shared or remote Gradle build cache
  # runs code on whoever builds. mob_new's template pinned 1.9.22 until the
  # Kotlin 2 migration; there is no 1.9.x fix. The Android build files are
  # app-owned and hand-edited, so this warns instead of patching (see
  # decisions/2026-08-25-detect-dont-autopatch-native-source.md).
  defp check_kotlin_gradle_plugin, do: __kotlin_gradle_plugin_rows__(File.cwd!())

  @kgp_cve "CVE-2026-53914 (GHSA-r937-wjx7-w2jp), code execution through unsafe " <>
             "deserialization of Gradle build-cache metadata. Reaches any build that " <>
             "uses a shared or remote build cache; the shipped app is not affected"

  @doc false
  # The doctor rows for the Android project under `root`. Public for tests.
  @spec __kotlin_gradle_plugin_rows__(Path.t()) :: [tuple()]
  def __kotlin_gradle_plugin_rows__(root) do
    root
    |> MobDev.KotlinGradlePlugin.check()
    |> Enum.map(&kotlin_gradle_plugin_row/1)
  end

  defp kotlin_gradle_plugin_row({:vulnerable, path, versions}) do
    {:warn, "Kotlin Gradle plugin (#{path})",
     "Kotlin #{Enum.join(versions, ", ")} is below 2.4.20: #{@kgp_cve}",
     "Port the Kotlin 2 migration from a freshly generated app (mix mob.new) " <>
       "or mob_new's android/build.gradle.eex and android/app/build.gradle.eex: " <>
       "kotlin-gradle-plugin and compose-compiler-gradle-plugin 2.4.21 on the " <>
       "buildscript classpath with AGP 9.3.3 and the Gradle 9.7.0 wrapper; in " <>
       "app/build.gradle drop the kotlin-android plugin, composeOptions and " <>
       "kotlinOptions, and apply org.jetbrains.kotlin.plugin.compose. mob_new's " <>
       "CHANGELOG (MOB-497) lists every edit."}
  end

  defp kotlin_gradle_plugin_row({:builtin_kotlin_unpinned, path, agp}) do
    {:warn, "Kotlin Gradle plugin (#{path})",
     "AGP #{agp} declares no Kotlin Gradle plugin, so its built-in Kotlin " <>
       "runs on the KGP 2.2.10 AGP 9 depends on, below 2.4.20: #{@kgp_cve}",
     "Add `classpath 'org.jetbrains.kotlin:kotlin-gradle-plugin:2.4.21'` to " <>
       "android/build.gradle's buildscript dependencies (as mob_new's template " <>
       "does), plus compose-compiler-gradle-plugin at the same version if the " <>
       "app uses Compose."}
  end

  # ── Android targetSdk vs Google Play (MOB-619) ────────────────────────────
  #
  # Play rejects new apps and updates whose targetSdk is below its current
  # requirement (36 since 2026-08-31, 37 from 2027-08-31). mob_new's template
  # targeted 35 until MOB-619 moved it to 37; existing apps keep their own
  # app/build.gradle, so this reports instead of patching.
  defp check_target_sdk, do: __target_sdk_rows__(File.cwd!(), Date.utc_today())

  @doc false
  # The doctor rows for the Android app under `root` on `today`. Public for tests.
  @spec __target_sdk_rows__(Path.t(), Date.t()) :: [tuple()]
  def __target_sdk_rows__(root, today) do
    case MobDev.TargetSdk.check(root, today) do
      nil ->
        []

      {:below, path, target, required} ->
        [
          {:warn, "Android targetSdk (#{path})",
           "targetSdk #{target}: Google Play has rejected new apps and updates below " <>
             "API #{required.level} since #{required.since}",
           "Move to mob_new's current template: targetSdk 37, compileSdk 37 with " <>
             "compileSdkMinor 1, Compose BOM 2026.12.00 and Java 11. mob_new's CHANGELOG " <>
             "(MOB-619) lists every Gradle edit; then retest on an Android 17 device, " <>
             "since targetSdk 37 opts the app into Android 17's behaviour changes."}
        ]

      {:meets, path, target, nil} ->
        [{:ok, "Android targetSdk (#{path})", "targetSdk #{target}", nil}]

      {:meets, path, target, next} ->
        [
          {:ok, "Android targetSdk (#{path})",
           "targetSdk #{target}; Google Play requires API #{next.level} from #{next.since}", nil}
        ]
    end
  end

  # ── Plugin build options ──────────────────────────────────────────────────────
  #
  # When activated plugins contribute native code, the native build passes
  # -Dplugin_* flags to the project's build.zig files. An app scaffolded before
  # the plugin system declares no b.option for them, and Zig hard-rejects an
  # unknown -D flag — half a build in, with nothing pointing at the real cause.
  # Surface the mismatch up front.

  @plugin_build_options %{
    "android/app/src/main/jni/build.zig" => ~w(plugin_c_nifs plugin_zig_nifs plugin_jni_sources),
    "ios/build.zig" => ~w(plugin_c_nifs plugin_swift_files plugin_frameworks),
    "ios/build_device.zig" => ~w(plugin_c_nifs plugin_swift_files plugin_frameworks)
  }

  defp check_plugin_build_options do
    case MobDev.Plugin.activated() do
      [] ->
        []

      _activated ->
        for {path, required} <- @plugin_build_options,
            {:ok, content} <- [File.read(path)],
            missing = __missing_plugin_options__(content, required),
            missing != [] do
          {:warn, "plugin options (#{path})",
           "doesn't declare #{Enum.join(missing, ", ")} — the native build emits " <>
             "these -D flags for activated plugins' native code, and Zig rejects " <>
             "unknown options",
           "Port the plugin option block into #{path} from a freshly generated " <>
             "app (mix mob.new) or mob_new's templates"}
        end
    end
  end

  @doc false
  # Pure kernel: which plugin -D option names the build file doesn't declare.
  # Detection is the quoted option name (how every template's b.option call
  # spells it). Public for tests.
  @spec __missing_plugin_options__(String.t(), [String.t()]) :: [String.t()]
  def __missing_plugin_options__(content, required) do
    Enum.reject(required, &String.contains?(content, "\"#{&1}\""))
  end

  # MOB-609. The native build passes -Dexqlite_src only when exqlite is in the
  # dependency tree, and an Android build.zig scaffolded before that requires
  # it: an app without exqlite fails the build. Say so before the build does.
  @android_build_zig "android/app/src/main/jni/build.zig"

  defp check_exqlite_build_option do
    case File.read(@android_build_zig) do
      {:ok, content} -> __exqlite_build_check__(MobDev.Exqlite.c_src(), content)
      {:error, _} -> []
    end
  end

  @doc false
  # Pure kernel: the doctor result for exqlite's c_src (nil without exqlite)
  # and the Android build.zig's source. Public for tests.
  @spec __exqlite_build_check__(Path.t() | nil, String.t()) :: [tuple()]
  def __exqlite_build_check__(nil, content) do
    if MobDev.Exqlite.android_build_zig_requires_src?(content) do
      [
        {:warn, "exqlite option (#{@android_build_zig})",
         "requires -Dexqlite_src, which the native build passes only when exqlite " <>
           "is a dependency, so the Android build fails",
         MobDev.Exqlite.android_template_upgrade()}
      ]
    else
      []
    end
  end

  def __exqlite_build_check__(_c_src, _content), do: []

  # Zig 0.17.0 removed `Build.build_root`. iOS templates generated against
  # 0.17.0-dev.269 still call `b.build_root.handle.openDir` to glob mob Swift
  # sources; configure then exits with `no field named 'build_root'`. 0.17.0
  # also caches the configure phase, so a glob without
  # `b.dependOnDirectoryContents` misses a Swift file mob adds until the zig
  # cache is cleared.
  @swift_glob_fix "Before the Swift glob, add `b.dependOnDirectoryContents(.{ " <>
                    ".cwd_relative = b.fmt(\"{s}/ios\", .{mob_dir}) });`, and open " <>
                    "the directory with `std.Io.Dir.openDirAbsolute(...)`, not " <>
                    "`b.build_root.handle.openDir(...)`. Or copy the block from a " <>
                    "freshly generated app (mob_new's ios/build.zig.eex)."

  defp check_ios_zig_build_root do
    for path <- ["ios/build.zig", "ios/build_device.zig"],
        {:ok, content} <- [File.read(path)],
        status = __ios_swift_glob_status__(content),
        status != :ok do
      case status do
        :build_root ->
          {:fail, "zig 0.17.0 (#{path})", "uses b.build_root, which Zig 0.17.0 removed",
           @swift_glob_fix}

        :untracked ->
          {:warn, "zig 0.17.0 (#{path})",
           "the mob/ios Swift glob isn't a configure dependency, so a Swift file " <>
             "mob adds is missed until the zig cache is cleared", @swift_glob_fix}
      end
    end
  end

  # MOB-201. The native build passes -Dios_sdk_defines (MOB_IOS_SDK_27_1, ...)
  # only to a build file that declares the option; an older one builds with
  # mob's code for newer iOS SDKs, iPhone Duo's included, compiled out.
  defp check_ios_sdk_defines_option do
    for path <- ["ios/build.zig", "ios/build_device.zig"],
        {:ok, content} <- [File.read(path)],
        row <- __ios_sdk_defines_check__(path, content),
        do: row
  end

  defp ios_build_files_without_sdk_defines do
    for path <- ["ios/build.zig", "ios/build_device.zig"],
        {:ok, content} <- [File.read(path)],
        not MobDev.NativeBuild.ios_build_file_takes_sdk_defines?(content),
        do: path
  end

  @doc false
  # Pure kernel of check_ios_sdk_defines_option/0. Public for tests.
  @spec __ios_sdk_defines_check__(String.t(), String.t()) :: [tuple()]
  def __ios_sdk_defines_check__(path, content) do
    if MobDev.NativeBuild.ios_build_file_takes_sdk_defines?(content) do
      []
    else
      [
        {:warn, "iOS SDK defines (#{path})",
         "doesn't declare the ios_sdk_defines option, so mob's code for newer iOS " <>
           "SDKs (#{Toolchain.duo_sdk_define()}: iPhone Duo) is compiled out of the app",
         "Port the ios_sdk_defines option from mob_new's ios/build.zig.eex and " <>
           "ios/build_device.zig.eex; mob_new's CHANGELOG (MOB-201) lists the edits."}
      ]
    end
  end

  @doc false
  # :build_root when Zig code (not a comment or string) reads `build_root` off
  # `b`, whitespace and line breaks allowed around the dot; :untracked for a
  # glob opened with openDirAbsolute without the generated template's
  # `b.dependOnDirectoryContents` on `"{s}/ios"` (a call on some other
  # directory doesn't count); else :ok.
  @spec __ios_swift_glob_status__(String.t()) :: :ok | :build_root | :untracked
  def __ios_swift_glob_status__(content) do
    code = zig_strip(content, false, [])

    tracked =
      Regex.compile!(
        "\\bb\\s*\\.\\s*dependOnDirectoryContents\\s*\\(\\s*\\.\\{\\s*\\.cwd_relative\\s*=" <>
          "\\s*b\\s*\\.\\s*fmt\\s*\\(\\s*\"\\{s\\}/ios\""
      )

    cond do
      Regex.match?(Regex.compile!("\\bb\\s*\\.\\s*build_root\\b"), code) ->
        :build_root

      String.contains?(code, "openDirAbsolute") and
          not Regex.match?(tracked, zig_strip(content, true, [])) ->
        :untracked

      true ->
        :ok
    end
  end

  # Blanks out `//` comments and `\\` multiline-string lines, keeping
  # newlines. Quoted string/char literals are kept when `keep_strings`, else
  # blanked.
  defp zig_strip(<<>>, _keep, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
  defp zig_strip(<<"//", rest::binary>>, keep, acc), do: zig_strip(skip_line(rest), keep, acc)
  defp zig_strip(<<"\\\\", rest::binary>>, keep, acc), do: zig_strip(skip_line(rest), keep, acc)

  defp zig_strip(<<q, rest::binary>>, keep, acc) when q in [?", ?'] do
    {literal, rest} = take_literal(rest, q, [q])
    zig_strip(rest, keep, [if(keep, do: literal, else: " ") | acc])
  end

  defp zig_strip(<<c, rest::binary>>, keep, acc), do: zig_strip(rest, keep, [c | acc])

  defp skip_line(rest) do
    case :binary.split(rest, "\n") do
      [_, after_newline] -> "\n" <> after_newline
      [_] -> ""
    end
  end

  # Consumes a literal after its opening quote; returns its text and the rest.
  defp take_literal(<<"\\", e, rest::binary>>, q, acc), do: take_literal(rest, q, [e, ?\\ | acc])
  defp take_literal(<<q, rest::binary>>, q, acc), do: {Enum.reverse([q | acc]), rest}
  defp take_literal(<<"\n", _::binary>> = rest, _q, acc), do: {Enum.reverse(acc), rest}
  defp take_literal(<<c, rest::binary>>, q, acc), do: take_literal(rest, q, [c | acc])
  defp take_literal(<<>>, _q, acc), do: {Enum.reverse(acc), ""}

  # ── Installed-but-inactive NIF plugins (MOB-281) ─────────────────────────────
  #
  # Same check `mix mob.deploy --native` prints: a dep shipping a NIF that isn't
  # in `config :mob, :plugins` never gets its NIF built in, and its on_load
  # tolerates that — the first signal is :nif_not_loaded at the first call.

  defp check_inactive_nif_plugins do
    activated = MobDev.Plugin.NifActivation.activated()

    activated
    |> MobDev.Plugin.NifActivation.inactive_nif_plugins(notify_ignored: false)
    |> __inactive_nif_plugins_check__(activated)
  end

  @doc false
  # Pure kernel: the doctor row for the inactive NIF plugins (none → no row).
  # Public for tests.
  @spec __inactive_nif_plugins_check__([atom()], [atom()]) :: [tuple()]
  def __inactive_nif_plugins_check__([], _activated), do: []

  def __inactive_nif_plugins_check__(inactive, activated) do
    names = Enum.map_join(inactive, ", ", &to_string/1)
    config_line = MobDev.Plugin.NifActivation.config_line(activated, inactive)

    [
      {:warn, "plugin activation",
       "installed but not activated, though they ship NIFs: #{names} — their " <>
         "native code is not built in, so their NIF calls fail with :nif_not_loaded",
       "Set in mob.exs:  #{config_line}  — then run:  mix mob.deploy --native"}
    ]
  end

  # ── Driver_tab manifest drift ────────────────────────────────────────────────
  #
  # If the project uses the per-app generated driver_tab (Phase 0 of the build
  # system migration), check that on-disk priv/generated/driver_tab_*.c match
  # what the current :static_nifs declaration would produce. Drift means
  # someone changed the manifest but didn't run `mix mob.regen_driver_tab`.

  defp check_driver_tab do
    paths = Mix.Tasks.Mob.RegenDriverTab.target_paths()

    case Enum.filter([paths.ios, paths.android], &File.exists?/1) do
      [] ->
        []

      _present ->
        nifs = Mix.Tasks.Mob.RegenDriverTab.resolved_nifs()
        ios_expected = MobDev.StaticNifs.generate(:ios, nifs) |> IO.iodata_to_binary()
        android_expected = MobDev.StaticNifs.generate(:android, nifs) |> IO.iodata_to_binary()

        drifted =
          [{paths.ios, ios_expected}, {paths.android, android_expected}]
          |> Enum.filter(fn {path, expected} ->
            File.exists?(path) and File.read!(path) != expected
          end)
          |> Enum.map(fn {path, _} -> path end)

        case drifted do
          [] ->
            {:ok, "driver_tab", "in sync with :static_nifs", nil}

          paths ->
            {:warn, "driver_tab",
             "drift detected — these files don't match :static_nifs:\n  - " <>
               Enum.join(paths, "\n  - "), "Run:  mix mob.regen_driver_tab"}
        end
    end
  end

  defp check_deps_fetched do
    lock_exists = File.exists?("mix.lock")
    deps_dir = File.exists?("deps") and File.ls!("deps") != []

    cond do
      not lock_exists ->
        {:warn, "mix deps", "mix.lock not found — dependencies have never been fetched",
         "Run:  mix deps.get"}

      not deps_dir ->
        {:fail, "mix deps", "deps/ directory is empty — dependencies not fetched",
         "Run:  mix deps.get"}

      true ->
        # Count packages in lock vs fetched dirs as a quick sanity check
        locked = count_locked_deps()
        fetched = File.ls!("deps") |> length()

        if fetched < locked do
          {:warn, "mix deps",
           "#{fetched} of #{locked} locked deps present in deps/ — may be incomplete",
           "Run:  mix deps.get"}
        else
          {:ok, "mix deps", "#{fetched} deps fetched", nil}
        end
    end
  end

  defp count_locked_deps do
    case File.read("mix.lock") do
      {:ok, content} ->
        # Each dep appears as a quoted key on its own line: "dep_name": {
        content
        |> String.split("\n")
        |> Enum.count(&Regex.match?(Regex.compile!("^\\s+\"[^\"]+\":"), &1))

      _ ->
        0
    end
  end

  defp check_compiled do
    beam_dirs =
      case File.ls("_build/dev/lib") do
        {:ok, libs} ->
          libs
          |> Enum.map(&"_build/dev/lib/#{&1}/ebin")
          |> Enum.filter(&File.dir?/1)
          |> Enum.filter(fn dir ->
            case File.ls(dir) do
              {:ok, files} -> Enum.any?(files, &String.ends_with?(&1, ".beam"))
              _ -> false
            end
          end)

        {:error, _} ->
          []
      end

    cond do
      not File.dir?("_build/dev") ->
        {:fail, "compiled", "_build/dev not found — project has never been compiled",
         "Run:  mix deps.get && mix compile"}

      beam_dirs == [] ->
        {:fail, "compiled", "_build/dev/lib has no compiled BEAMs — nothing to push to devices",
         "Run:  mix compile"}

      true ->
        total_beams =
          Enum.reduce(beam_dirs, 0, fn dir, acc ->
            case File.ls(dir) do
              {:ok, files} -> acc + Enum.count(files, &String.ends_with?(&1, ".beam"))
              _ -> acc
            end
          end)

        {:ok, "compiled", "#{total_beams} BEAMs in #{length(beam_dirs)} lib(s)", nil}
    end
  end

  # ── OTP cache checks ──────────────────────────────────────────────────────────

  defp check_otp_cache do
    checks = [__otp_dir_check__("Android", MobDev.OtpDownloader.android_otp_dir())]

    if macos?() do
      checks ++ [__otp_dir_check__("iOS simulator", MobDev.OtpDownloader.ios_sim_otp_dir())]
    else
      checks
    end
  end

  @doc false
  @spec __otp_dir_check__(String.t(), String.t()) ::
          {:ok | :warn | :fail, String.t(), String.t(), String.t() | nil}
  def __otp_dir_check__(label, dir) do
    name = Path.basename(dir)

    cond do
      not File.dir?(dir) ->
        {:fail, "OTP #{label}", "not downloaded — expected at #{dir}",
         "Run:  mix mob.install\n" <>
           "      (mix mob.deploy --native also downloads automatically)"}

      Path.wildcard(Path.join(dir, "erts-*")) == [] ->
        {:fail, "OTP #{label}",
         "directory exists but no erts-* found — extraction was incomplete",
         "Remove the stale directory and re-download:\n" <>
           "      rm -rf #{dir}\n" <>
           "      mix mob.install"}

      not MobDev.OtpDownloader.cached?(dir, name) ->
        {:warn, "OTP #{label}",
         "#{name} is incomplete or was not extracted from the pinned tarball " <>
           "(e.g. downloaded by an older mob_dev)",
         "The next native build re-downloads it; or run:  mix mob.install"}

      true ->
        erts =
          dir |> Path.join("erts-*") |> Path.wildcard() |> List.first() |> Path.basename()

        {:ok, "OTP #{label}", "#{name} (#{erts})", nil}
    end
  end

  # ── Device checks ─────────────────────────────────────────────────────────────

  defp check_devices do
    List.flatten([
      check_android_devices(),
      if(macos?(), do: check_ios_simulators(), else: [])
    ])
  end

  defp check_android_devices do
    case System.find_executable("adb") do
      nil ->
        # adb missing — already reported in Tools, skip here
        []

      _ ->
        case System.cmd("adb", ["devices"], stderr_to_stdout: true) do
          {out, 0} ->
            __android_device_results__(out, adb_devices_long())

          {out, rc} ->
            [
              {:fail, "Android devices", "adb devices failed (exit #{rc}): #{String.trim(out)}",
               "Check adb is working: adb devices"}
            ]
        end
    end
  end

  # `adb devices -l`, read for the model names only; "" when it fails.
  defp adb_devices_long do
    case System.cmd("adb", ["devices", "-l"], stderr_to_stdout: true) do
      {out, 0} -> out
      _ -> ""
    end
  end

  @doc false
  # The Android device rows of the report. The devices and their states come
  # from `adb devices`, where a tab separates the serial from the state: the
  # serial of a device connected over wireless debugging can contain a space
  # (`adb-R5CW3089HVB-AbCdEf (2)._adb-tls-connect._tcp`), and `adb devices -l`
  # pads the serial with spaces. That output (`devices_long`) is only searched
  # for each device's `model:`, by its whole serial. Pure.
  @spec __android_device_results__(String.t(), String.t()) ::
          [{:ok | :warn, String.t(), String.t(), String.t() | nil}]
  def __android_device_results__(devices, devices_long) do
    states =
      for line <- devices |> String.split("\n") |> Enum.drop(1),
          [serial, state] <- [line |> String.trim_trailing() |> String.split("\t", parts: 2)],
          do: {serial, state}

    authorized = for {serial, "device"} <- states, do: serial
    unauthorized = for {serial, "unauthorized"} <- states, do: serial
    offline = for {serial, "offline"} <- states, do: serial

    authorized_result =
      if authorized == [] do
        {:warn, "Android devices", "none authorized",
         "Connect a device via USB (enable USB Debugging) or start an emulator.\n" <>
           "      See: https://developer.android.com/studio/debug/dev-options"}
      else
        names =
          Enum.map_join(authorized, ", ", fn serial ->
            "#{android_model(devices_long, serial) || serial} (#{serial})"
          end)

        {:ok, "Android devices", names, nil}
      end

    unauthorized_results =
      for serial <- unauthorized do
        {:warn, "Android device #{serial}", "unauthorized — USB debugging prompt not accepted",
         "On the device: check for an 'Allow USB debugging?' dialog and tap Allow.\n" <>
           "      If it doesn't appear, disconnect and reconnect the USB cable."}
      end

    offline_results =
      for serial <- offline do
        {:warn, "Android device #{serial}",
         "offline — adb can see the device but cannot communicate",
         "Try: adb disconnect && adb kill-server && adb devices"}
      end

    [authorized_result | unauthorized_results] ++ offline_results
  end

  # The model `adb devices -l` lists for `serial` (underscores as spaces), or
  # nil. The line must start with the whole serial followed by the `device`
  # state, so `adb-X` does not take the model of `adb-X (2)…`.
  defp android_model(devices_long, serial) do
    line_re =
      Regex.compile!("\\A" <> Regex.escape(serial) <> "\\s+device\\s.*\\bmodel:(\\S+)")

    Enum.find_value(String.split(devices_long, "\n"), fn line ->
      case Regex.run(line_re, line) do
        [_, model] -> String.replace(model, "_", " ")
        nil -> nil
      end
    end)
  end

  defp check_ios_simulators do
    case System.find_executable("xcrun") do
      nil ->
        # xcrun missing — already reported in Tools
        []

      _ ->
        case System.cmd("xcrun", ["simctl", "list", "devices", "booted", "--json"],
               stderr_to_stdout: true
             ) do
          {out, 0} ->
            booted =
              case Jason.decode(out) do
                {:ok, %{"devices" => devs}} ->
                  devs
                  |> Map.values()
                  |> List.flatten()
                  |> Enum.filter(&(&1["state"] == "Booted"))

                _ ->
                  []
              end

            if booted == [] do
              [
                {:warn, "iOS simulator", "none booted",
                 "Open Simulator.app, or boot one from the command line:\n" <>
                   "      xcrun simctl list devices available   # find a UDID\n" <>
                   "      xcrun simctl boot <UDID>"}
              ]
            else
              names = Enum.map_join(booted, ", ", &"#{&1["name"]} (#{&1["udid"]})")
              [{:ok, "iOS simulator", names, nil}]
            end

          _ ->
            [{:warn, "iOS simulator", "xcrun simctl failed — cannot list simulators", nil}]
        end
    end
  rescue
    _ -> [{:warn, "iOS simulator", "could not query simulators", nil}]
  end

  # ── Output helpers ────────────────────────────────────────────────────────────

  defp print_check(:ok, label, detail, _fix) do
    IO.puts(
      "  #{ansi(:green)}✓#{ansi(:reset)} #{label}" <>
        if(detail, do: " — #{ansi(:faint)}#{detail}#{ansi(:reset)}", else: "")
    )
  end

  defp print_check(:warn, label, detail, fix) do
    IO.puts(
      "  #{ansi(:yellow)}⚠#{ansi(:reset)} #{label}" <>
        if(detail, do: " — #{detail}", else: "")
    )

    if fix, do: IO.puts("      #{ansi(:yellow)}#{indent_fix(fix)}#{ansi(:reset)}")
  end

  defp print_check(:fail, label, detail, fix) do
    IO.puts(
      "  #{ansi(:red)}✗#{ansi(:reset)} #{label}" <>
        if(detail, do: " — #{detail}", else: "")
    )

    if fix, do: IO.puts("      #{ansi(:red)}#{indent_fix(fix)}#{ansi(:reset)}")
  end

  # Continuation lines of a multi-line fix line up under its first line.
  defp indent_fix(fix), do: String.replace(fix, "\n", "\n      ")

  # ── Helpers ──────────────────────────────────────────────────────────────────

  defp has_android_project?, do: File.dir?("android")
  defp has_ios_project?, do: File.exists?("ios/build.zig")
  defp macos?, do: match?({:unix, :darwin}, :os.type())

  defp ansi(:cyan), do: IO.ANSI.cyan()
  defp ansi(:green), do: IO.ANSI.green()
  defp ansi(:yellow), do: IO.ANSI.yellow()
  defp ansi(:red), do: IO.ANSI.red()
  defp ansi(:bright), do: IO.ANSI.bright()
  defp ansi(:faint), do: IO.ANSI.faint()
  defp ansi(:reset), do: IO.ANSI.reset()
end
