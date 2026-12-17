defmodule MobDev.Emulators do
  @moduledoc """
  List, start, and stop Android emulators (AVDs) and iOS simulators, and
  create Android AVDs from the presets of Google's adaptive-app test matrix
  (`android_presets/0`, `create_android/2`).

  Backs `mix mob.emulators`. Pure-ish — each function shells out to `emulator`,
  `adb`, or `xcrun simctl` exactly once and returns a parsed result. UI-shape
  decisions (formatting, colors, exit codes) live in the Mix task.

  ## Naming

  Android calls them "emulators", iOS calls them "simulators". This module
  uses "emulator" for the cross-platform concept (configured-but-runnable
  virtual device) and reserves "simulator" for iOS-specific descriptions in
  the help text. The struct's `:platform` field disambiguates.
  """

  defstruct [:platform, :name, :id, :running, :serial, :runtime]

  @type t :: %__MODULE__{
          platform: :android | :ios,
          name: String.t(),
          # Android: AVD name (same as `:name`). iOS: UDID.
          id: String.t(),
          running: boolean(),
          # Android: adb serial (e.g. "emulator-5554") when running, else nil.
          # iOS: same as `:id` (sims have stable UDIDs whether booted or not).
          serial: String.t() | nil,
          # iOS only — e.g. "iOS 26.4".
          runtime: String.t() | nil
        }

  # ── Listing ─────────────────────────────────────────────────────────────────

  @doc """
  Returns all configured Android AVDs, including whether each is currently
  running. Returns `{:error, reason}` when the Android SDK isn't reachable.
  """
  @spec list_android() :: {:ok, [t()]} | {:error, String.t()}
  def list_android do
    with {:ok, emulator_bin} <- find_emulator_binary(),
         {avds_out, 0} <- run_cmd(emulator_bin, ["-list-avds"]),
         running <- running_android_serials() do
      avds =
        avds_out
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "INFO"))
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(fn avd_name ->
          serial = Map.get(running, avd_name)

          %__MODULE__{
            platform: :android,
            name: avd_name,
            id: avd_name,
            running: serial != nil,
            serial: serial,
            runtime: nil
          }
        end)

      {:ok, avds}
    else
      {:error, reason} -> {:error, reason}
      {output, _exit} -> {:error, "emulator command failed: #{String.trim(output)}"}
    end
  end

  @doc """
  Returns all installed iOS simulators (across runtimes) marked with their
  current state. Returns `{:error, reason}` on a non-macOS host or when
  xcrun isn't available.
  """
  @spec list_ios() :: {:ok, [t()]} | {:error, String.t()}
  def list_ios do
    cond do
      not macos?() ->
        {:error, "iOS simulators require macOS"}

      System.find_executable("xcrun") == nil ->
        {:error, "xcrun not found — install Xcode command-line tools"}

      true ->
        case run_cmd("xcrun", ["simctl", "list", "devices", "--json"]) do
          {output, 0} -> {:ok, parse_simctl_json(output)}
          {output, _} -> {:error, "simctl failed: #{String.trim(output)}"}
        end
    end
  end

  # ── Creating ────────────────────────────────────────────────────────────────

  @presets [
    %{
      id: "foldable-1-1",
      device: "foldable_1_1",
      label: "Foldable (1:1 inner display)",
      avd: "Mob_Foldable_1_1"
    },
    %{
      id: "foldable-4-3",
      device: "foldable_4_3",
      label: "Foldable (4:3 inner display)",
      avd: "Mob_Foldable_4_3"
    },
    %{id: "pixel-fold", device: "pixel_fold", label: "Pixel Fold", avd: "Mob_Pixel_Fold"},
    %{
      id: "pixel-9-pro-fold",
      device: "pixel_9_pro_fold",
      label: "Pixel 9 Pro Fold",
      avd: "Mob_Pixel_9_Pro_Fold"
    },
    %{
      id: "medium-tablet",
      device: "medium_tablet",
      label: "Medium Tablet",
      avd: "Mob_Medium_Tablet"
    }
  ]

  @default_api 36
  @default_tag "google_apis"

  @typedoc "An AVD preset: `id` is what `--create` takes, `device` the avdmanager profile."
  @type preset :: %{id: String.t(), device: String.t(), label: String.t(), avd: String.t()}

  @doc """
  The AVD presets `create_android/2` knows: the two foldables Google's
  adaptive-app quality tests name (1:1 and 4:3 inner display), the Pixel Fold
  and Pixel 9 Pro Fold, and a medium tablet.
  """
  @spec android_presets() :: [preset()]
  def android_presets, do: @presets

  @doc """
  Creates an AVD from a preset with avdmanager, and checks it was created.

  Downloads nothing. The system image (`system-images;android-<api>;<tag>;<abi>`)
  must already be installed, and the preset's device profile must be known to
  the installed command-line tools (`foldable_1_1` and `foldable_4_3` need
  cmdline-tools 24 or newer). When either is missing the error carries the
  exact `sdkmanager` command that installs it.

  Options: `:name` (default `<preset avd>_API_<api>`), `:api` (default
  #{@default_api}), `:tag` (default `"#{@default_tag}"`), `:abi` (default: the
  host's, `arm64-v8a` or `x86_64`).

  The AVD gets `hw.keyboard=yes` (avdmanager leaves it `no`; Android Studio
  sets it), so the host keyboard reaches the emulator as a hardware keyboard.

  The result's `:fold_states?` says whether the system image ships the
  device-state configuration for the profile (`data/misc/<device>/`); without
  it the emulator boots a foldable profile with its inner display only and
  cannot fold. On the API 36 and 37 images only the Pixel foldables have one,
  not the generic Foldable (1:1 / 4:3) profiles.
  """
  @spec create_android(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def create_android(preset_id, opts \\ []) do
    with {:ok, deps} <- create_deps(opts),
         {:ok, devices} <- avdmanager_device_ids(deps),
         {:ok, existing} <- deps.list_avds.(),
         env = %{
           sdk: deps.sdk,
           abi: opts[:abi] || deps.abi,
           sdkmanager: deps.sdkmanager,
           existing: existing,
           devices: devices,
           image_installed?: deps.image_installed?
         },
         {:ok, plan} <- create_plan(preset_id, opts, env),
         :ok <- refuse_leftover_dir(deps, plan.name) do
      result =
        with :ok <- run_avdmanager_create(deps, plan.args),
             do: configure_and_verify(deps, plan)

      case result do
        {:ok, avd} ->
          fold_dir = Path.join([plan.image_dir, "data", "misc", plan.preset.device])
          {:ok, Map.put(avd, :fold_states?, deps.dir?.(fold_dir))}

        {:error, reason} ->
          {:error, cleanup_note(reason, remove_partial(deps, plan.name))}
      end
    end
  end

  # `emulator -list-avds` lists an AVD by its `.ini`; a `<name>.avd` folder
  # left without one is not listed, makes avdmanager fail ("in the way"), and
  # is not this call's to remove.
  defp refuse_leftover_dir(deps, name) do
    dir = Path.join(deps.avd_home, "#{name}.avd")

    if deps.dir?.(dir),
      do:
        {:error,
         "An AVD named #{name} already exists (#{dir}). Pick another --name or delete it first."},
      else: :ok
  end

  defp cleanup_note(reason, nil), do: reason
  defp cleanup_note(reason, note), do: reason <> "; " <> note

  # What `create_android/2` touches outside itself. `opts[:deps]` replaces
  # it whole in tests: `cmd` (exe, args -> {output, status}), `list_avds`,
  # `image_installed?`, `dir?`, and the paths.
  defp create_deps(opts) do
    case Keyword.fetch(opts, :deps) do
      {:ok, deps} ->
        {:ok, deps}

      :error ->
        with {:ok, sdk} <- sdk_root(),
             {:ok, avdmanager} <- find_sdk_tool(sdk, "avdmanager") do
          {:ok,
           %{
             sdk: sdk,
             avdmanager: avdmanager,
             sdkmanager: sdk_tool_or_name(sdk, "sdkmanager"),
             abi: host_abi(),
             avd_home: avd_home(),
             cmd: &run_cmd/2,
             list_avds: &list_android_names/0,
             image_installed?: &File.exists?(Path.join(&1, "system.img")),
             dir?: &File.dir?/1
           }}
        end
    end
  end

  defp list_android_names do
    with {:ok, avds} <- list_android(), do: {:ok, Enum.map(avds, & &1.name)}
  end

  defp configure_and_verify(deps, plan) do
    with :ok <- set_hardware_keyboard(deps, plan.name), do: verify_created(deps, plan)
  end

  # A failed create can still leave an AVD (avdmanager failing late, or the
  # configuration or verification failing), which the next run refuses as
  # existing. Whatever the failure, remove one if it is there, and only say
  # it is gone once it is.
  defp remove_partial(deps, name) do
    if avd_present?(deps, name) do
      deps.cmd.(deps.avdmanager, ["delete", "avd", "-n", name])

      if avd_present?(deps, name),
        do: "remove the partly created AVD with `#{deps.avdmanager} delete avd -n #{name}`",
        else: "removed the partly created AVD #{name}"
    end
  end

  defp avd_present?(deps, name) do
    listed? =
      case deps.list_avds.() do
        {:ok, names} -> name in names
        {:error, _} -> false
      end

    listed? or deps.dir?.(Path.join(deps.avd_home, "#{name}.avd"))
  end

  @doc false
  # The pure part of `create_android/2`: which preset, which image, and the
  # avdmanager arguments, or why not. `env.image_installed?` is called with
  # the image directory; `env.devices` is `avdmanager list device -c`;
  # `env.sdkmanager` is the path the install hints name.
  @spec create_plan(String.t(), keyword(), map()) :: {:ok, map()} | {:error, String.t()}
  def create_plan(preset_id, opts, env) do
    api = Keyword.get(opts, :api, @default_api)
    tag = Keyword.get(opts, :tag, @default_tag)
    package = "system-images;android-#{api};#{tag};#{env.abi}"
    image_dir = Path.join([env.sdk, "system-images", "android-#{api}", tag, env.abi])
    sdkmanager = env.sdkmanager

    with {:ok, preset} <- find_preset(preset_id) do
      name = opts[:name] || "#{preset.avd}_API_#{api}"

      cond do
        name in env.existing ->
          {:error, "An AVD named #{name} already exists. Pick another --name or delete it first."}

        not env.image_installed?.(image_dir) ->
          {:error,
           "System image #{package} is not installed. Install it with:\n\n" <>
             "    #{sdkmanager} \"#{package}\"\n\nmob_dev downloads nothing itself."}

        preset.device not in env.devices ->
          {:error,
           "Device profile #{preset.device} (#{preset.label}) is unknown to the installed " <>
             "command-line tools. Update them with:\n\n" <>
             "    #{sdkmanager} \"cmdline-tools;latest\""}

        true ->
          {:ok,
           %{
             preset: preset,
             name: name,
             package: package,
             image_dir: image_dir,
             args: ["create", "avd", "-n", name, "-k", package, "-d", preset.device]
           }}
      end
    end
  end

  defp find_preset(id) do
    case Enum.find(@presets, &(&1.id == id)) do
      nil ->
        {:error,
         "Unknown preset #{inspect(id)}. Presets: #{Enum.map_join(@presets, ", ", & &1.id)}."}

      preset ->
        {:ok, preset}
    end
  end

  @doc false
  @spec parse_device_ids(String.t()) :: [String.t()]
  def parse_device_ids(output) do
    output
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ["Warning:", "Error:"])))
  end

  defp avdmanager_device_ids(deps) do
    case deps.cmd.(deps.avdmanager, ["list", "device", "-c"]) do
      {output, 0} -> {:ok, parse_device_ids(output)}
      {output, _} -> {:error, "avdmanager list device failed: #{String.trim(output)}"}
    end
  end

  # avdmanager asks "Do you wish to create a custom hardware profile? [no]"
  # on stdin; System.cmd cannot write stdin, so answer through sh. The
  # arguments travel as positional parameters, never through the shell
  # string.
  defp run_avdmanager_create(deps, args) do
    case deps.cmd.("sh", ["-c", ~s(printf 'no\\n' | "$0" "$@"), deps.avdmanager | args]) do
      {_, 0} -> :ok
      {output, _} -> {:error, "avdmanager create avd failed: #{String.trim(output)}"}
    end
  end

  defp set_hardware_keyboard(deps, name) do
    path = avd_config_path(deps.avd_home, name)

    case File.read(path) do
      {:ok, ini} -> write_config(path, put_ini_key(ini, "hw.keyboard", "yes"))
      {:error, reason} -> {:error, "could not read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp write_config(path, ini) do
    case File.write(path, ini) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not write #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc false
  # Sets `key=value` in an AVD config.ini, replacing an existing line.
  @spec put_ini_key(String.t(), String.t(), String.t()) :: String.t()
  def put_ini_key(ini, key, value) do
    lines = String.split(ini, "\n", trim: true)
    entry = "#{key}=#{value}"
    key? = &(&1 |> String.split("=", parts: 2) |> hd() |> String.trim() == key)

    lines =
      if Enum.any?(lines, key?),
        do: Enum.map(lines, &if(key?.(&1), do: entry, else: &1)),
        else: lines ++ [entry]

    Enum.join(lines, "\n") <> "\n"
  end

  @doc false
  @spec parse_ini(String.t()) :: %{String.t() => String.t()}
  def parse_ini(ini) do
    ini
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, "=", parts: 2) do
        [k, v] -> [{String.trim(k), String.trim(v)}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  # The effect, not avdmanager's exit code: the emulator lists the AVD and
  # its config names the preset's device and image.
  defp verify_created(deps, plan) do
    path = avd_config_path(deps.avd_home, plan.name)

    with {:ok, avds} <- deps.list_avds.(),
         true <- plan.name in avds || :not_listed,
         {:ok, ini} <- File.read(path) do
      config = parse_ini(ini)
      image = plan.package |> String.split(";") |> tl() |> Enum.join("/")

      if config["hw.device.name"] == plan.preset.device and
           String.starts_with?(config["image.sysdir.1"] || "", "system-images/#{image}") and
           config["hw.keyboard"] == "yes" do
        {:ok, %{name: plan.name, preset: plan.preset, package: plan.package, config: path}}
      else
        {:error, "AVD #{plan.name} was created but #{path} does not match the preset"}
      end
    else
      :not_listed ->
        {:error, "avdmanager succeeded but `emulator -list-avds` has no #{plan.name}"}

      {:error, reason} when is_atom(reason) ->
        {:error, "could not read #{path}: #{reason}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec avd_config_path(String.t(), String.t()) :: String.t()
  def avd_config_path(home, name), do: Path.join([home, "#{name}.avd", "config.ini"])

  defp avd_home do
    cond do
      dir = System.get_env("ANDROID_AVD_HOME") -> dir
      dir = System.get_env("ANDROID_USER_HOME") -> Path.join(dir, "avd")
      dir = System.get_env("ANDROID_EMULATOR_HOME") -> Path.join(dir, "avd")
      true -> Path.expand("~/.android/avd")
    end
  end

  defp sdk_tool_or_name(sdk, tool) do
    case find_sdk_tool(sdk, tool) do
      {:ok, path} -> path
      {:error, _} -> tool
    end
  end

  defp host_abi do
    arch = to_string(:erlang.system_info(:system_architecture))
    if String.starts_with?(arch, ["aarch64", "arm64"]), do: "arm64-v8a", else: "x86_64"
  end

  # ── Starting ────────────────────────────────────────────────────────────────

  @doc """
  Starts an Android AVD by name. Returns `:ok` once the emulator process is
  spawned (it boots in the background; `adb wait-for-device` is the caller's
  responsibility if they need to know when it's ready).
  """
  @spec start_android(String.t()) :: :ok | {:error, String.t()}
  def start_android(avd_name) when is_binary(avd_name) do
    case find_emulator_binary() do
      {:ok, emulator_bin} ->
        # Detach: emulator runs in background; we don't wait. stdin/out/err
        # are pointed at /dev/null so this Mix process can exit cleanly.
        port =
          Port.open({:spawn_executable, emulator_bin}, [
            :binary,
            :exit_status,
            args: ["-avd", avd_name],
            env: [{~c"DYLD_FALLBACK_LIBRARY_PATH", false}]
          ])

        # Detach the port so the emulator survives our exit.
        Port.close(port)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Boots an iOS simulator by UDID and brings the Simulator.app to focus.
  No-op-with-success if the sim is already booted.
  """
  @spec start_ios(String.t()) :: :ok | {:error, String.t()}
  def start_ios(udid) when is_binary(udid) do
    case run_cmd("xcrun", ["simctl", "boot", udid]) do
      {_, 0} ->
        # Open Simulator.app so the user can see it. `-a Simulator` is a no-op
        # if it's already open. Errors here are non-fatal.
        run_cmd("open", ["-a", "Simulator"])
        :ok

      {output, _} ->
        # `simctl boot` returns non-zero when already booted — treat that as ok.
        if String.contains?(output, "Booted") or String.contains?(output, "current state") do
          :ok
        else
          {:error, "simctl boot failed: #{String.trim(output)}"}
        end
    end
  end

  # ── Stopping ────────────────────────────────────────────────────────────────

  @doc """
  Shuts down a running Android emulator by adb serial (e.g. "emulator-5554").
  """
  @spec stop_android(String.t()) :: :ok | {:error, String.t()}
  def stop_android(serial) when is_binary(serial) do
    case run_cmd("adb", ["-s", serial, "emu", "kill"]) do
      {_, 0} -> :ok
      {output, _} -> {:error, "adb emu kill failed: #{String.trim(output)}"}
    end
  end

  @doc """
  Shuts down a booted iOS simulator by UDID. Pass the literal string `"all"`
  to shut down every booted simulator at once (`xcrun simctl shutdown all`).
  """
  @spec stop_ios(String.t()) :: :ok | {:error, String.t()}
  def stop_ios(udid_or_all) when is_binary(udid_or_all) do
    case run_cmd("xcrun", ["simctl", "shutdown", udid_or_all]) do
      {_, 0} -> :ok
      {output, _} -> {:error, "simctl shutdown failed: #{String.trim(output)}"}
    end
  end

  # ── Locate the Android `emulator` binary ────────────────────────────────────
  #
  # Resolution order, picking the first that exists:
  #   1. `<project>/android/local.properties` `sdk.dir` + /emulator/emulator
  #      (matches what mix mob.doctor / mix mob.deploy already use)
  #   2. `$ANDROID_HOME` env var
  #   3. `$ANDROID_SDK_ROOT` env var (older form)
  #   4. `~/Library/Android/sdk` (Android Studio default on macOS)
  #   5. `~/Android/Sdk` (Android Studio default on Linux)

  @doc false
  @spec find_emulator_binary(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def find_emulator_binary(project_dir \\ nil) do
    candidates =
      project_dir
      |> sdk_dir_candidates()
      |> Enum.map(&Path.join([&1, "emulator", "emulator"]))

    case Enum.find(candidates, &File.exists?/1) do
      nil ->
        {:error,
         "Could not find the Android `emulator` binary. Set ANDROID_HOME or " <>
           "configure android/local.properties (run from a project directory)."}

      bin ->
        {:ok, bin}
    end
  end

  defp sdk_dir_candidates(project_dir) do
    Enum.reject(
      [
        sdk_dir_from_project(project_dir),
        System.get_env("ANDROID_HOME"),
        System.get_env("ANDROID_SDK_ROOT"),
        Path.expand("~/Library/Android/sdk"),
        Path.expand("~/Android/Sdk")
      ],
      &is_nil/1
    )
  end

  # The SDK the emulator binary comes from, so avdmanager and the emulator
  # read the same system images.
  defp sdk_root do
    with {:ok, bin} <- find_emulator_binary(), do: {:ok, bin |> Path.dirname() |> Path.dirname()}
  end

  @doc false
  # `cmdline-tools/latest` first, then any other installed cmdline-tools
  # version, then PATH.
  @spec find_sdk_tool(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def find_sdk_tool(sdk, tool) do
    versioned =
      [sdk, "cmdline-tools", "*", "bin", tool]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.sort_by(&tools_version/1, :desc)

    candidates = [Path.join([sdk, "cmdline-tools", "latest", "bin", tool]) | versioned]

    case Enum.find(candidates, &File.exists?/1) || System.find_executable(tool) do
      nil ->
        {:error,
         "Could not find #{tool} under #{sdk}/cmdline-tools. Install the Android SDK " <>
           "Command-line Tools (Android Studio → SDK Manager → SDK Tools)."}

      path ->
        {:ok, path}
    end
  end

  @doc false
  # `cmdline-tools/<version>/bin/<tool>` -> comparable version, so 24.0
  # sorts above 9.0; names that are not versions sort lowest.
  @spec tools_version(String.t()) :: [integer()]
  def tools_version(path) do
    dir = path |> Path.dirname() |> Path.dirname() |> Path.basename()

    case Regex.run(Regex.compile!("^\\d+(\\.\\d+)*$"), dir) do
      [version | _] -> version |> String.split(".") |> Enum.map(&String.to_integer/1)
      nil -> [-1]
    end
  end

  defp sdk_dir_from_project(nil) do
    case File.cwd() do
      {:ok, cwd} -> sdk_dir_from_project(cwd)
      _ -> nil
    end
  end

  defp sdk_dir_from_project(dir) do
    case MobDev.NativeBuild.read_sdk_dir(dir) do
      {:ok, sdk} -> sdk
      _ -> nil
    end
  end

  # ── Currently running Android emulators (avd_name → serial) ─────────────────

  defp running_android_serials do
    case run_cmd("adb", ["devices", "-l"]) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.drop(1)
        |> Enum.map(&adb_line_serial_if_emulator/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.map(fn serial -> {serial, avd_name_for_serial(serial)} end)
        |> Enum.reject(fn {_serial, avd} -> is_nil(avd) end)
        |> Map.new(fn {serial, avd} -> {avd, serial} end)

      _ ->
        %{}
    end
  end

  defp adb_line_serial_if_emulator(line) do
    case String.split(line, " ", parts: 2) do
      [serial | _] when serial != "" ->
        if String.starts_with?(serial, "emulator-"), do: serial, else: nil

      _ ->
        nil
    end
  end

  defp avd_name_for_serial(serial) do
    case run_cmd("adb", ["-s", serial, "emu", "avd", "name"]) do
      {output, 0} ->
        # `adb emu avd name` returns the AVD name on the first line, then "OK".
        output
        |> String.split("\n", trim: true)
        |> Enum.find(&(&1 != "" and &1 != "OK"))
        |> case do
          nil -> nil
          line -> String.trim(line)
        end

      _ ->
        nil
    end
  end

  # ── simctl JSON parser ──────────────────────────────────────────────────────

  @doc false
  @spec parse_simctl_json(String.t()) :: [t()]
  def parse_simctl_json(json) do
    case decode_json(json) do
      {:ok, %{"devices" => runtimes}} ->
        Enum.flat_map(runtimes, fn {runtime_id, sims} ->
          runtime_label = pretty_runtime(runtime_id)

          sims
          |> Enum.filter(fn sim ->
            # Some entries have isAvailable=false (deprecated runtimes); skip.
            Map.get(sim, "isAvailable", true)
          end)
          |> Enum.map(fn sim ->
            %__MODULE__{
              platform: :ios,
              name: sim["name"],
              id: sim["udid"],
              running: sim["state"] == "Booted",
              serial: sim["udid"],
              runtime: runtime_label
            }
          end)
        end)

      _ ->
        []
    end
  end

  # com.apple.CoreSimulator.SimRuntime.iOS-26-4 → "iOS 26.4"
  # com.apple.CoreSimulator.SimRuntime.watchOS-11-0 → "watchOS 11.0"
  defp pretty_runtime(id) do
    case Regex.run(Regex.compile!("SimRuntime\\.([A-Za-z]+)-(\\d+)-(\\d+)$"), id) do
      [_, os, major, minor] -> "#{os} #{major}.#{minor}"
      _ -> id
    end
  end

  defp decode_json(json) do
    {:ok, :json.decode(json)}
  rescue
    _ -> :error
  end

  # ── Helpers ─────────────────────────────────────────────────────────────────

  defp run_cmd(cmd, args), do: System.cmd(cmd, args, stderr_to_stdout: true)

  defp macos?, do: match?({:unix, :darwin}, :os.type())
end
