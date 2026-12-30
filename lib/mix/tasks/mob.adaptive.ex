defmodule Mix.Tasks.Mob.Adaptive do
  use Mix.Task

  @shortdoc "Fold, rotate, split and resize an Android device for adaptive-layout tests"

  @moduledoc """
  Drives the configuration changes of Google's adaptive-app quality tests
  (rotation, fold and unfold, split screen, window resize) on a booted
  Android emulator or device, and checks that each one took effect. Needs
  Android 12 (API 31) or newer.

  ## Usage

      mix mob.adaptive state                  # posture, rotation, size, dp, tasks
      mix mob.adaptive fold                   # foldable emulators only
      mix mob.adaptive unfold
      mix mob.adaptive half-open              # tabletop / book posture
      mix mob.adaptive rotate 90              # 0, 90, 180, 270, or auto
      mix mob.adaptive split [PACKAGE]        # PACKAGE next to Settings
      mix mob.adaptive split [PACKAGE] --with com.android.chrome --position left
      mix mob.adaptive unsplit [PACKAGE]
      mix mob.adaptive resize 1200x1800       # display size in pixels
      mix mob.adaptive resize 600dp           # width in dp, height kept
      mix mob.adaptive resize reset
      mix mob.adaptive keyboard               # connect a USB keyboard until Enter

  `PACKAGE` defaults to the current project's Android package; the app must
  be running. Every command except `state` waits until WindowManager shows
  the change (the device-state service's posture, the display's rotation,
  rotation lock, size and configuration, the app task's bounds) and fails,
  saying what the device reports, if it does not within `--timeout`
  milliseconds (default 20000, adb calls included). It then prints the new
  state. It does not wait for the app itself to handle the change. A resize
  that fails puts the previous display size back.

  `keyboard` connects a virtual USB keyboard (Android's `uinput`), waits for
  Enter, then disconnects it: the external-keyboard connect and disconnect of
  T-Keyboard_Input. Type on it with `adb shell input keyboard text …`.

  `resize` overrides the whole display's size (`adb shell wm size`): the app
  sees the same configuration change as a window resize. Undo it with
  `resize reset`; the override survives reboots.

  Fold, unfold and half-open use the emulator console and need an AVD whose
  system image can fold it. On the API 36 images, the Pixel Fold and
  Pixel 9 Pro Fold profiles fold; Google's generic Foldable (1:1 and 4:3
  inner display) profiles boot with only their inner display and report no
  fold states. See `mix mob.emulators --create`.

  ## Device selection

  `--device ID` picks the device (`mix mob.devices` ids). Without it the one
  connected emulator is used; a physical device is only used when named,
  since rotation locks and size overrides persist on it. Devices another
  agent-device session has claimed are skipped unless named.

  The same controls are `MobDev.Adaptive` functions, for tests and agents.
  """

  alias MobDev.{Adaptive, DeviceLeases, TaskTargets}
  alias MobDev.Discovery.Android
  alias Mix.Tasks.Mob.Deploy

  @switches [device: :keep, with: :string, position: :string, timeout: :integer]

  @impl Mix.Task
  def run(argv) do
    if MobDev.TaskHelp.help_requested?(argv) do
      MobDev.TaskHelp.print_module_help(__MODULE__)
    else
      case parse_args(argv) do
        {:ok, command} -> Enum.each(select_devices!(command.devices), &run_command(&1, command))
        {:error, message} -> Mix.raise(message)
      end
    end
  end

  @doc false
  # argv -> the action, its argument and options; pure, so the whole
  # grammar is tested without a device.
  @spec parse_args([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def parse_args(argv) do
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches)

    with :ok <- no_invalid(invalid),
         {:ok, action} <- parse_action(args),
         {:ok, position} <- parse_position(opts[:position]) do
      adaptive_opts =
        [with: opts[:with], position: position, timeout: opts[:timeout]]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      {:ok, %{action: action, devices: Keyword.get_values(opts, :device), opts: adaptive_opts}}
    end
  end

  defp no_invalid([]), do: :ok

  defp no_invalid(invalid),
    do: {:error, "Unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}"}

  defp parse_action(["state"]), do: {:ok, :state}
  defp parse_action(["fold"]), do: {:ok, :fold}
  defp parse_action(["unfold"]), do: {:ok, :unfold}
  defp parse_action(["half-open"]), do: {:ok, :half_open}
  defp parse_action(["rotate", "auto"]), do: {:ok, {:rotate, :auto}}

  # The angle exactly as written: "090" or "+90" is not one (MOB-639).
  defp parse_action(["rotate", degrees]) when degrees in ~w(0 90 180 270),
    do: {:ok, {:rotate, String.to_integer(degrees)}}

  defp parse_action(["rotate", degrees]),
    do: {:error, "rotate takes 0, 90, 180, 270 or auto, got #{inspect(degrees)}"}

  defp parse_action(["split"]), do: {:ok, {:split, nil}}
  defp parse_action(["split", package]), do: {:ok, {:split, package}}
  defp parse_action(["unsplit"]), do: {:ok, {:unsplit, nil}}
  defp parse_action(["unsplit", package]), do: {:ok, {:unsplit, package}}
  defp parse_action(["resize", "reset"]), do: {:ok, :reset_size}
  defp parse_action(["resize", spec]), do: {:ok, {:resize, spec}}
  defp parse_action(["keyboard"]), do: {:ok, :keyboard}

  defp parse_action([]),
    do: {:error, "Missing command. Run `mix help mob.adaptive` for the list."}

  defp parse_action(args),
    do: {:error, "Unknown command #{inspect(Enum.join(args, " "))}. Run `mix help mob.adaptive`."}

  defp parse_position(nil), do: {:ok, nil}
  defp parse_position("left"), do: {:ok, :left}
  defp parse_position("right"), do: {:ok, :right}

  defp parse_position(other),
    do: {:error, "--position takes left or right, got #{inspect(other)}"}

  defp select_devices!(ids) do
    case TaskTargets.resolve(Android.list_devices(), ids, leases: DeviceLeases.load()) do
      {:ok, devices} -> devices
      {:error, reason, context} -> Mix.raise(Deploy.target_error(reason, context, ids))
    end
  end

  defp run_command(device, %{action: :keyboard, opts: opts}) do
    case Adaptive.attach_keyboard(device.serial, opts) do
      {:ok, keyboard} ->
        IO.gets("#{device.serial}: keyboard connected. Press Enter to disconnect it. ")

        case Adaptive.detach_keyboard(keyboard, opts) do
          :ok -> IO.puts("#{device.serial}: keyboard disconnected.")
          {:error, reason} -> Mix.raise("#{device.serial}: #{reason}")
        end

      {:error, reason} ->
        Mix.raise("#{device.serial}: #{reason}")
    end
  end

  defp run_command(device, %{action: action, opts: opts}) do
    serial = device.serial

    case execute(serial, action, opts) do
      {:ok, state} -> print_state(serial, action, state)
      {:error, reason} -> Mix.raise("#{serial}: #{reason}")
    end
  end

  defp execute(serial, :state, opts), do: Adaptive.state(serial, opts)
  defp execute(serial, :fold, opts), do: Adaptive.fold(serial, opts)
  defp execute(serial, :unfold, opts), do: Adaptive.unfold(serial, opts)
  defp execute(serial, :half_open, opts), do: Adaptive.half_open(serial, opts)
  defp execute(serial, {:rotate, degrees}, opts), do: Adaptive.rotate(serial, degrees, opts)
  defp execute(serial, {:split, pkg}, opts), do: Adaptive.split(serial, package(pkg), opts)
  defp execute(serial, {:unsplit, pkg}, opts), do: Adaptive.unsplit(serial, package(pkg), opts)
  defp execute(serial, :reset_size, opts), do: Adaptive.reset_size(serial, opts)

  # One --timeout for the whole command: the resize gets what the state
  # read left.
  defp execute(serial, {:resize, spec}, opts) do
    started = System.monotonic_time(:millisecond)
    timeout = Keyword.get(opts, :timeout, 20_000)

    with {:ok, state} <- Adaptive.state(serial, opts),
         {:ok, size} <- Adaptive.parse_size_spec(spec, state) do
      case timeout - (System.monotonic_time(:millisecond) - started) do
        left when left > 0 -> Adaptive.resize(serial, size, Keyword.put(opts, :timeout, left))
        _ -> {:error, "timed out after #{timeout} ms reading the display before resizing"}
      end
    end
  end

  defp package(nil), do: MobDev.Config.bundle_id()
  defp package(package), do: package

  defp print_state(serial, action, state) do
    IO.puts(
      "#{IO.ANSI.green()}#{serial}#{IO.ANSI.reset()} #{action_label(action)}: " <>
        Adaptive.describe(state)
    )

    if action == :state do
      state.tasks
      |> Enum.filter(& &1.visible)
      |> Enum.each(fn task ->
        {l, t, r, b} = task.bounds

        IO.puts(
          "  task #{task.id} #{task.component} [#{l},#{t}][#{r},#{b}] display #{task.display}"
        )
      end)
    end
  end

  defp action_label(action) when is_atom(action),
    do: action |> to_string() |> String.replace("_", "-")

  defp action_label({name, nil}), do: to_string(name)
  defp action_label({name, arg}), do: "#{name} #{arg}"
end
