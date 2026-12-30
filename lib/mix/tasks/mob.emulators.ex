defmodule Mix.Tasks.Mob.Emulators do
  use Mix.Task

  @shortdoc "List, create, start, and stop Android emulators / iOS simulators"

  @moduledoc """
  Manage virtual devices: Android emulators (AVDs) and iOS simulators.

  ## Examples

      mix mob.emulators                        # list all (default)
      mix mob.emulators --list                 # same as above
      mix mob.emulators --list --android       # Android only
      mix mob.emulators --list --ios           # iOS only

      mix mob.emulators --start --id Pixel_8_API_34
      mix mob.emulators --start --id 78354490

      mix mob.emulators --stop --id emulator-5554
      mix mob.emulators --stop --id 78354490
      mix mob.emulators --stop --all           # everything booted

      mix mob.emulators --presets              # the AVD presets --create takes
      mix mob.emulators --create foldable-1-1
      mix mob.emulators --create foldable-4-3 --name My_Fold --api 35

  `--id` accepts the same display IDs `mix mob.devices` shows, plus AVD
  names. For Android the running serial (`emulator-5554`) also works.

  ## Creating Android AVDs

  `--create PRESET` creates an AVD with avdmanager from one of the presets
  of Google's adaptive-app test matrix:

    * `foldable-1-1` — Foldable (1:1 inner display)
    * `foldable-4-3` — Foldable (4:3 inner display)
    * `pixel-fold` — Pixel Fold
    * `pixel-9-pro-fold` — Pixel 9 Pro Fold
    * `medium-tablet` — Medium Tablet

  The AVD is named `<preset>_API_<api>` (for example
  `Mob_Foldable_1_1_API_36`) unless `--name` is given. `--api` picks the
  system image's API level (default 36), `--tag` its variant (default
  `google_apis`); the ABI is the host's. Hardware keyboard input is turned
  on, so the host keyboard types into the emulator as an external keyboard.

  On the API 36 and 37 system images only the Pixel foldables can fold:
  the generic Foldable (1:1 and 4:3) profiles boot with their inner display
  and no fold states, because the images ship no device-state configuration
  for them. The task says so when it creates one. Use them for the 1:1 and
  4:3 inner-display checks (letterboxing, multi-window), and `pixel-fold` or
  `pixel-9-pro-fold` for fold and unfold.

  Nothing is downloaded: the system image must already be installed, and
  the two generic foldable profiles need command-line tools 24 or newer.
  When either is missing the task prints the `sdkmanager` command that
  installs it and stops. Installing iOS simulator runtimes stays out of
  scope (use Xcode).

  Fold, posture, rotation, split screen and window size of a booted AVD
  are `mix mob.adaptive`.
  """

  alias MobDev.{Device, Emulators}

  @switches [
    list: :boolean,
    start: :boolean,
    stop: :boolean,
    android: :boolean,
    ios: :boolean,
    id: :string,
    all: :boolean,
    create: :string,
    presets: :boolean,
    name: :string,
    api: :string,
    tag: :string
  ]

  @impl Mix.Task
  def run(args) do
    if MobDev.TaskHelp.help_requested?(args) do
      MobDev.TaskHelp.print_module_help(__MODULE__)
    else
      case parse_args(args) do
        {:ok, :create, opts} -> do_create(opts)
        {:ok, :presets, _opts} -> do_presets()
        {:ok, :start, opts} -> do_start(opts)
        {:ok, :stop, opts} -> do_stop(opts)
        {:ok, :list, opts} -> do_list(opts)
        {:error, message} -> Mix.raise(message)
      end
    end
  end

  @actions [:create, :presets, :start, :stop, :list]

  @boolean_names for {name, :boolean} <- @switches, do: Atom.to_string(name)

  # The options each action reads; anything else given with it is an error.
  @action_options %{
    list: [:list, :android, :ios],
    presets: [:presets],
    start: [:start, :id],
    stop: [:stop, :id, :all, :android, :ios],
    create: [:create, :name, :api, :tag]
  }

  @doc false
  # argv -> {action, opts}. Unknown options, bad values (`--api banana`),
  # negated switches (`--no-stop`), stray arguments, two actions at once and
  # an option the action does not read are errors, not ignored.
  @spec parse_args([String.t()]) :: {:ok, atom(), keyword()} | {:error, String.t()}
  def parse_args(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        # \A and \z, not ^ and $: `$` also matches before a trailing newline,
        # which let `--api "36\n"` through (MOB-639).
        if opts[:api] && not Regex.match?(Regex.compile!("\\A\\d+(\\.\\d+)?\\z"), opts[:api]) do
          {:error, "Invalid option(s): --api #{opts[:api]} (an API level like 36 or 37.0)"}
        else
          select_action(opts, args)
        end

      {_opts, [], invalid} ->
        {:error, "Invalid option(s): #{Enum.map_join(invalid, ", ", &format_invalid/1)}"}

      {_opts, rest, _} ->
        {:error, "Unexpected argument(s): #{Enum.join(rest, " ")}"}
    end
  end

  # OptionParser turns `--no-stop` and `--stop=false` into `stop: false`; an
  # action is picked by the key alone, so `--no-stop --all` would stop
  # everything. A later `--stop` overwrites that `false`, so a negation is
  # read from argv as well (MOB-639). A token starting with `--` is never
  # taken as a switch's value, and none counts after `--`.
  defp select_action(opts, args) do
    written =
      for arg <- Enum.take_while(args, &(&1 != "--")),
          name = negated_name(arg),
          name in @boolean_names,
          do: "--no-" <> name

    negated = Enum.uniq(written ++ for({key, false} <- opts, do: "--no-#{key}"))

    with [] <- negated,
         {:ok, action} <- single_action(opts),
         :ok <- only_action_options(action, opts),
         :ok <- id_or_all(action, opts) do
      {:ok, action, opts}
    else
      [_ | _] -> {:error, "Invalid option(s): #{Enum.join(negated, ", ")}"}
      {:error, _} = error -> error
    end
  end

  defp negated_name("--no-" <> name), do: name

  defp negated_name("--" <> switch) do
    case String.split(switch, "=", parts: 2) do
      [name, "false"] -> name
      _ -> nil
    end
  end

  defp negated_name(_arg), do: nil

  defp single_action(opts) do
    case Enum.filter(@actions, &Keyword.has_key?(opts, &1)) do
      [] -> {:ok, :list}
      [action] -> {:ok, action}
      many -> {:error, "Pick one of #{Enum.map_join(many, ", ", &"--#{&1}")}."}
    end
  end

  defp only_action_options(action, opts) do
    case Keyword.keys(opts) -- Map.fetch!(@action_options, action) do
      [] -> :ok
      extra -> {:error, "#{Enum.map_join(extra, ", ", &"--#{&1}")} do not go with --#{action}."}
    end
  end

  defp id_or_all(:stop, opts) do
    if Keyword.has_key?(opts, :id) and Keyword.has_key?(opts, :all),
      do: {:error, "--stop takes --id or --all, not both."},
      else: :ok
  end

  defp id_or_all(_action, _opts), do: :ok

  defp format_invalid({switch, nil}), do: switch
  defp format_invalid({switch, value}), do: "#{switch} #{value}"

  # ── List ──────────────────────────────────────────────────────────────────

  defp do_list(opts) do
    # Both shown if neither flag specified, otherwise only the requested one(s).
    android? = Keyword.get(opts, :android, false)
    ios? = Keyword.get(opts, :ios, false)
    # `or` short-circuits, so the right operand only evaluates when the
    # left is false — at which point `not android?` / `not ios?` is
    # redundant and Elixir 1.20's type checker flags it. Simplified:
    # show the unrequested one only when the requested one isn't asked
    # for at all (i.e. no flags → show both).
    show_android = android? or not ios?
    show_ios = ios? or not android?

    IO.puts("")

    if show_android do
      print_android_section()
      IO.puts("")
    end

    if show_ios do
      print_ios_section()
      IO.puts("")
    end
  end

  defp print_android_section do
    IO.puts("#{cyan()}Android emulators (AVDs)#{reset()}")

    case Emulators.list_android() do
      {:ok, []} ->
        IO.puts(
          "  (no AVDs configured — `mix mob.emulators --create foldable-1-1`, or Android Studio)"
        )

      {:ok, avds} ->
        Enum.each(avds, &print_avd/1)

      {:error, reason} ->
        IO.puts("  #{yellow()}#{reason}#{reset()}")
    end
  end

  defp print_ios_section do
    IO.puts("#{cyan()}iOS simulators#{reset()}")

    case Emulators.list_ios() do
      {:ok, sims} ->
        # Group by runtime and sort booted-first within each group.
        sims
        |> Enum.sort_by(&{&1.runtime, not &1.running, &1.name})
        |> Enum.each(&print_sim/1)

      {:error, reason} ->
        IO.puts("  #{yellow()}#{reason}#{reset()}")
    end
  end

  defp print_avd(%Emulators{platform: :android} = a) do
    dot = if a.running, do: "#{green()}●#{reset()}", else: "○"
    suffix = if a.running, do: " #{dim()}(running, #{a.serial})#{reset()}", else: ""
    IO.puts("  #{dot}  #{bold()}#{a.name}#{reset()}#{suffix}")
  end

  defp print_sim(%Emulators{platform: :ios} = s) do
    dot = if s.running, do: "#{green()}●#{reset()}", else: "○"
    state = if s.running, do: "booted, ", else: ""
    short_id = String.replace(s.id, "-", "") |> String.slice(0, 8) |> String.downcase()

    IO.puts(
      "  #{dot}  #{bold()}#{pad(s.name, 28)}#{reset()} #{s.runtime}  #{dim()}(#{state}#{short_id})#{reset()}"
    )
  end

  # ── Create ────────────────────────────────────────────────────────────────

  defp do_presets do
    IO.puts("#{cyan()}Android AVD presets (mix mob.emulators --create PRESET)#{reset()}")

    Enum.each(Emulators.android_presets(), fn p ->
      IO.puts("  #{bold()}#{pad(p.id, 15)}#{reset()} #{p.label}  #{dim()}(#{p.device})#{reset()}")
    end)
  end

  defp do_create(opts) do
    create_opts = Keyword.take(opts, [:name, :api, :tag])

    case Emulators.create_android(opts[:create], create_opts) do
      {:ok, avd} ->
        IO.puts(
          "#{green()}Created#{reset()} #{bold()}#{avd.name}#{reset()} " <>
            "(#{avd.preset.label}, #{avd.package})"
        )

        IO.puts("  #{dim()}#{avd.config}#{reset()}")

        if foldable?(avd.preset) and not avd.fold_states? do
          IO.puts(
            "  #{yellow()}This system image has no device-state configuration for " <>
              "#{avd.preset.device}: the AVD has the inner display's size but cannot fold. " <>
              "For fold and unfold, use pixel-fold or pixel-9-pro-fold.#{reset()}"
          )
        end

        IO.puts("  Start it with `mix mob.emulators --start --id #{avd.name}`.")

      {:error, reason} ->
        Mix.raise(reason)
    end
  end

  defp foldable?(%{device: device}), do: String.contains?(device, "fold")

  # ── Start ─────────────────────────────────────────────────────────────────

  defp do_start(opts) do
    id = opts[:id]

    if is_nil(id) do
      Mix.raise("--start requires --id <id>. See `mix mob.emulators --list` for IDs.")
    end

    case resolve(id) do
      {:android, %Emulators{name: avd_name, running: false}} ->
        IO.puts("Starting Android emulator: #{avd_name}")

        case Emulators.start_android(avd_name) do
          :ok ->
            IO.puts(
              "#{green()}Started.#{reset()} (boots in background — `adb wait-for-device` to block)"
            )

          {:error, reason} ->
            Mix.raise(reason)
        end

      {:android, %Emulators{name: avd_name, running: true, serial: serial}} ->
        IO.puts("Already running: #{avd_name} (#{serial})")

      {:ios, %Emulators{name: name, id: udid, running: false}} ->
        IO.puts("Booting iOS simulator: #{name}")

        case Emulators.start_ios(udid) do
          :ok -> IO.puts("#{green()}Booted.#{reset()}")
          {:error, reason} -> Mix.raise(reason)
        end

      {:ios, %Emulators{name: name, running: true}} ->
        IO.puts("Already booted: #{name}")

      :not_found ->
        Mix.raise("No emulator/simulator matched #{inspect(id)}. Run `mix mob.emulators --list`.")
    end
  end

  # ── Stop ──────────────────────────────────────────────────────────────────

  defp do_stop(opts) do
    cond do
      opts[:all] ->
        do_stop_all(opts)

      opts[:id] ->
        do_stop_one(opts[:id])

      true ->
        Mix.raise(
          "--stop needs either --id <id> or --all. " <>
            "Use --all to stop every running emulator/simulator."
        )
    end
  end

  defp do_stop_one(id) do
    case resolve(id) do
      {:android, %Emulators{running: true, serial: serial, name: name}} ->
        IO.puts("Stopping Android emulator: #{name} (#{serial})")

        case Emulators.stop_android(serial) do
          :ok -> IO.puts("#{green()}Stopped.#{reset()}")
          {:error, reason} -> Mix.raise(reason)
        end

      {:android, %Emulators{running: false, name: name}} ->
        IO.puts("Not running: #{name}")

      {:ios, %Emulators{running: true, id: udid, name: name}} ->
        IO.puts("Shutting down iOS simulator: #{name}")

        case Emulators.stop_ios(udid) do
          :ok -> IO.puts("#{green()}Stopped.#{reset()}")
          {:error, reason} -> Mix.raise(reason)
        end

      {:ios, %Emulators{running: false, name: name}} ->
        IO.puts("Not booted: #{name}")

      :not_found ->
        Mix.raise("No emulator/simulator matched #{inspect(id)}. Run `mix mob.emulators --list`.")
    end
  end

  defp do_stop_all(opts) do
    # Both shown if neither flag specified, otherwise only the requested one(s).
    android? = Keyword.get(opts, :android, false)
    ios? = Keyword.get(opts, :ios, false)
    # `or` short-circuits, so the right operand only evaluates when the
    # left is false — at which point `not android?` / `not ios?` is
    # redundant and Elixir 1.20's type checker flags it. Simplified:
    # show the unrequested one only when the requested one isn't asked
    # for at all (i.e. no flags → show both).
    show_android = android? or not ios?
    show_ios = ios? or not android?

    running =
      []
      |> then(fn acc ->
        if show_android do
          case Emulators.list_android() do
            {:ok, avds} -> acc ++ Enum.filter(avds, & &1.running)
            _ -> acc
          end
        else
          acc
        end
      end)
      |> then(fn acc ->
        if show_ios do
          case Emulators.list_ios() do
            {:ok, sims} -> acc ++ Enum.filter(sims, & &1.running)
            _ -> acc
          end
        else
          acc
        end
      end)

    if running == [] do
      IO.puts("No running emulators or simulators.")
    else
      names = Enum.map_join(running, ", ", & &1.name)
      IO.puts("Stopping #{length(running)} running: #{names}")

      Enum.each(running, fn
        %Emulators{platform: :android, serial: serial, name: name} ->
          case Emulators.stop_android(serial) do
            :ok -> IO.puts("  #{green()}✓#{reset()} #{name}")
            {:error, reason} -> IO.puts("  #{red()}✗#{reset()} #{name}: #{reason}")
          end

        %Emulators{platform: :ios, id: udid, name: name} ->
          case Emulators.stop_ios(udid) do
            :ok -> IO.puts("  #{green()}✓#{reset()} #{name}")
            {:error, reason} -> IO.puts("  #{red()}✗#{reset()} #{name}: #{reason}")
          end
      end)
    end
  end

  # ── Resolution ────────────────────────────────────────────────────────────

  # Try Android first then iOS — they don't share id formats so collisions
  # are vanishingly rare. Match against the AVD name (Android), the running
  # adb serial (Android), the UDID (iOS), or the 8-char display id (iOS).
  defp resolve(id) do
    android_match =
      case Emulators.list_android() do
        {:ok, avds} -> Enum.find(avds, &android_id_match?(&1, id))
        _ -> nil
      end

    if android_match do
      {:android, android_match}
    else
      case Emulators.list_ios() do
        {:ok, sims} ->
          case Enum.find(sims, &ios_id_match?(&1, id)) do
            nil -> :not_found
            sim -> {:ios, sim}
          end

        _ ->
          :not_found
      end
    end
  end

  defp android_id_match?(%Emulators{name: name, serial: serial}, id) do
    String.downcase(name) == String.downcase(id) or
      (serial != nil and String.downcase(serial) == String.downcase(id))
  end

  defp ios_id_match?(%Emulators{id: udid}, id) do
    # Build a fake Device just to reuse Device.match_id?/2's "display_id or serial"
    # logic. Simulator display_id = first 8 hex chars of UDID with dashes removed.
    fake = %Device{platform: :ios, type: :simulator, serial: udid}
    Device.match_id?(fake, id)
  end

  # ── ANSI helpers ──────────────────────────────────────────────────────────

  defp cyan, do: IO.ANSI.cyan()
  defp green, do: IO.ANSI.green()
  defp yellow, do: IO.ANSI.yellow()
  defp red, do: IO.ANSI.red()
  defp bold, do: IO.ANSI.bright()
  defp dim, do: IO.ANSI.faint()
  defp reset, do: IO.ANSI.reset()

  defp pad(s, n) do
    pad_len = max(n - String.length(s), 0)
    s <> String.duplicate(" ", pad_len)
  end
end
