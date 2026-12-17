defmodule MobDev.Adaptive do
  @moduledoc """
  Drives the configuration changes of Google's adaptive-app quality tests on
  a booted Android device from the host: fold, unfold and half-open a
  foldable emulator, rotate, enter and leave split screen, and resize the
  display.

  Backs `mix mob.adaptive`, and is meant to be called from tests and agents
  too: every function takes an adb serial and returns `{:ok, state}` or
  `{:error, reason}`.

  Each control checks its effect, not adb's exit code: after issuing the
  command it re-reads the device (`state/1`) until the change shows, and
  returns an error naming what it saw when it does not within the timeout
  (`:timeout` option, default 20 000 ms). `adb emu` exits 0 even when the
  emulator console answers `KO:`, so its reply is parsed as well.

  What each control uses, and what it checks:

    * `fold/2`, `unfold/2`, `half_open/2` — emulator console `fold`, `unfold`,
      `posture 2`; the device-state service's committed state becomes
      `CLOSED`, `OPENED`, `HALF_OPENED`. Emulators only.
    * `rotate/3` — `wm user-rotation lock N` (`free` for `:auto`); the
      default display's rotation becomes N.
    * `split/3`, `unsplit/3` — the WM Shell's `splitscreen moveToSideStage`
      and `exitSplitScreen`; the app's task gets bounds narrower than the
      display, or the full display back.
    * `resize/3`, `reset_size/2` — `wm size WxH` and `wm size reset`; the
      default display's current size becomes WxH. This resizes the whole
      display, which the app sees as a window resize (new
      `screenWidthDp`/`smallestScreenWidthDp`); it is not a freeform window.
    * `attach_keyboard/2`, `detach_keyboard/2` — a virtual USB keyboard
      through the `uinput` shell command; the input service lists it as an
      external keyboard, then stops listing it.

  The pure kernel (`parse_state/1`, `parse_emu_reply/1`, `parse_size_spec/2`
  and the command builders) is public for testing.
  """

  @separator "@@MOB@@"

  @state_script Enum.join(
                  [
                    "cmd device_state state",
                    "wm size",
                    "wm density",
                    "dumpsys window displays",
                    "am stack list"
                  ],
                  "; echo #{@separator}; "
                )

  @posture_names %{
    "CLOSED" => :closed,
    "HALF_OPENED" => :half_opened,
    "OPENED" => :opened,
    "REAR_DISPLAY_MODE" => :rear_display,
    "CONCURRENT_INNER_DEFAULT" => :concurrent_inner_default,
    "DEFAULT" => :default
  }

  @default_partner "com.android.settings"

  defstruct [
    :posture,
    :rotation,
    :display_size,
    :physical_size,
    :override_size,
    :density,
    :screen_dp,
    :orientation,
    tasks: []
  ]

  @type task_info :: %{
          id: non_neg_integer(),
          component: String.t(),
          package: String.t() | nil,
          display: non_neg_integer() | nil,
          bounds: {integer(), integer(), integer(), integer()} | nil,
          visible: boolean()
        }

  @type t :: %__MODULE__{
          posture: atom() | String.t() | nil,
          rotation: 0 | 90 | 180 | 270 | nil,
          display_size: {pos_integer(), pos_integer()} | nil,
          physical_size: {pos_integer(), pos_integer()} | nil,
          override_size: {pos_integer(), pos_integer()} | nil,
          density: pos_integer() | nil,
          screen_dp: %{sw: integer(), w: integer(), h: integer()} | nil,
          orientation: :portrait | :landscape | nil,
          tasks: [task_info()]
        }

  # ── State ─────────────────────────────────────────────────────────────────

  @doc """
  Reads the default display's posture, rotation, size, density and
  configuration, and the activity tasks, in one `adb shell` call.

  `posture` is the device-state service's committed state: `:opened`,
  `:half_opened`, `:closed`, `:rear_display`, or `:default` on a device with
  no fold states (a tablet, or a foldable profile the system image has no
  device-state configuration for).
  """
  @spec state(String.t()) :: {:ok, t()} | {:error, String.t()}
  def state(serial) do
    case adb(serial, ["shell", @state_script]) do
      {:ok, output} -> {:ok, parse_state(output)}
      error -> error
    end
  end

  @doc false
  @spec state_script() :: String.t()
  def state_script, do: @state_script

  @doc false
  @spec parse_state(String.t()) :: t()
  def parse_state(output) do
    sections = output |> String.replace("\r\n", "\n") |> String.split(@separator)
    [device_state, wm_size, wm_density, displays, stacks] = pad_sections(sections, 5)
    display = display_section(displays, 0)

    %__MODULE__{
      posture: parse_posture(device_state),
      physical_size: capture_size(wm_size, "Physical size: (\\d+)x(\\d+)"),
      override_size: capture_size(wm_size, "Override size: (\\d+)x(\\d+)"),
      density:
        capture_int(wm_density, "Override density: (\\d+)") ||
          capture_int(wm_density, "Physical density: (\\d+)"),
      display_size: capture_size(display, " cur=(\\d+)x(\\d+)"),
      rotation: capture_int(display, "mDisplayRotation=ROTATION_(\\d+)"),
      screen_dp: parse_screen_dp(display),
      orientation: parse_orientation(display),
      tasks: parse_stack_list(stacks)
    }
  end

  defp pad_sections(sections, n), do: Enum.take(sections ++ List.duplicate("", n), n)

  @doc false
  @spec parse_posture(String.t()) :: atom() | String.t() | nil
  def parse_posture(output) do
    case Regex.run(Regex.compile!("Committed state: DeviceState\\{[^}]*name='([A-Z_]+)'"), output) do
      [_, name] -> Map.get(@posture_names, name, name)
      _ -> nil
    end
  end

  # `dumpsys window displays` lists every display; on API 36 the outer
  # display of a foldable can come first. The app runs on display 0.
  defp display_section(output, id) do
    output
    |> String.split(Regex.compile!("\\n(?=\\s*Display: mDisplayId=)"))
    |> Enum.find("", &String.match?(&1, Regex.compile!("^\\s*Display: mDisplayId=#{id}\\b")))
  end

  defp parse_screen_dp(display) do
    case Regex.run(Regex.compile!(" sw(\\d+)dp w(\\d+)dp h(\\d+)dp "), display) do
      [_, sw, w, h] -> %{sw: to_int(sw), w: to_int(w), h: to_int(h)}
      _ -> nil
    end
  end

  defp parse_orientation(display) do
    case Regex.run(Regex.compile!(" sw\\d+dp w\\d+dp h\\d+dp .*? (port|land) "), display) do
      [_, "port"] -> :portrait
      [_, "land"] -> :landscape
      _ -> nil
    end
  end

  @doc false
  # `am stack list`: root tasks (`RootTask id=… displayId=N`) and their
  # tasks (`taskId=N: <component> bounds=[l,t][r,b] … visible=true`).
  @spec parse_stack_list(String.t()) :: [task_info()]
  def parse_stack_list(output) do
    root_re = Regex.compile!("^\\s*RootTask id=\\d+ .*displayId=(\\d+)")

    task_re =
      Regex.compile!(
        "^\\s*taskId=(\\d+): (\\S+) bounds=\\[(-?\\d+),(-?\\d+)\\]\\[(-?\\d+),(-?\\d+)\\].*visible=(true|false)"
      )

    output
    |> String.split("\n")
    |> Enum.reduce({nil, []}, fn line, {display, acc} ->
      cond do
        match = Regex.run(root_re, line) ->
          {to_int(Enum.at(match, 1)), acc}

        match = Regex.run(task_re, line) ->
          [_, id, component, l, t, r, b, visible] = match
          {display, [task(id, component, {l, t, r, b}, visible, display) | acc]}

        true ->
          {display, acc}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp task(id, component, {l, t, r, b}, visible, display) do
    %{
      id: to_int(id),
      component: component,
      package: component_package(component),
      display: display,
      bounds: {to_int(l), to_int(t), to_int(r), to_int(b)},
      visible: visible == "true"
    }
  end

  defp component_package(component) do
    case String.split(component, "/", parts: 2) do
      [package, _] -> package
      _ -> nil
    end
  end

  @doc """
  The topmost task of `package` on the default display, or `nil`.
  """
  @spec app_task(t(), String.t()) :: task_info() | nil
  def app_task(%__MODULE__{tasks: tasks}, package) do
    Enum.find(tasks, &(&1.package == package and &1.display in [0, nil]))
  end

  @doc """
  True when `package`'s task is visible and smaller than the display: split
  screen (or any multi-window mode).
  """
  @spec split?(t(), String.t()) :: boolean()
  def split?(%__MODULE__{display_size: {w, h}} = state, package) do
    case app_task(state, package) do
      %{visible: true, bounds: {l, t, r, b}} -> r - l < w or b - t < h
      _ -> false
    end
  end

  def split?(%__MODULE__{}, _package), do: false

  # ── Fold and posture ──────────────────────────────────────────────────────

  @doc "Folds a foldable emulator (console `fold`); waits for posture `:closed`."
  @spec fold(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def fold(serial, opts \\ []), do: posture(serial, :closed, opts)

  @doc "Unfolds a foldable emulator (console `unfold`); waits for posture `:opened`."
  @spec unfold(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def unfold(serial, opts \\ []), do: posture(serial, :opened, opts)

  @doc "Half-opens a foldable emulator (console `posture 2`); waits for `:half_opened`."
  @spec half_open(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def half_open(serial, opts \\ []), do: posture(serial, :half_opened, opts)

  @doc false
  @spec posture_command(:closed | :opened | :half_opened) :: [String.t()]
  def posture_command(:closed), do: ["emu", "fold"]
  def posture_command(:opened), do: ["emu", "unfold"]
  def posture_command(:half_opened), do: ["emu", "posture", "2"]

  defp posture(serial, target, opts) do
    with :ok <- require_emulator(serial),
         {:ok, before} <- state(serial),
         :ok <- require_foldable(before),
         {:ok, reply} <- adb(serial, posture_command(target)),
         :ok <- parse_emu_reply(reply) do
      await(serial, opts, "posture #{target}", &posture_settled?(&1, before, target))
    end
  end

  @doc false
  # The device-state service commits the posture before the default display
  # moves between the inner and outer screen, so a fold that crosses screens
  # is done only once the display size has changed too.
  @spec posture_settled?(t(), t(), atom()) :: boolean()
  def posture_settled?(%__MODULE__{} = now, %__MODULE__{} = before, target) do
    now.posture == target and
      (screen(before.posture) == screen(target) or now.display_size != before.display_size)
  end

  defp screen(posture) when posture in [:closed, :rear_display], do: :outer
  defp screen(_posture), do: :inner

  defp require_emulator("emulator-" <> _), do: :ok

  defp require_emulator(serial),
    do: {:error, "#{serial} is not an emulator; fold and posture need the emulator console"}

  defp require_foldable(%__MODULE__{posture: posture})
       when posture in [:opened, :half_opened, :closed, :rear_display],
       do: :ok

  defp require_foldable(%__MODULE__{posture: posture}) do
    {:error,
     "the device has no fold states (device state #{inspect(posture)}). Use a foldable AVD " <>
       "whose system image has a device-state configuration for its profile " <>
       "(`mix mob.emulators --create pixel-fold`)"}
  end

  @doc false
  # The emulator console answers `OK` or `KO: <reason>`; `adb emu` exits 0
  # either way.
  @spec parse_emu_reply(String.t()) :: :ok | {:error, String.t()}
  def parse_emu_reply(reply) do
    case Regex.run(Regex.compile!("^KO:\\s*(.*)$", "m"), reply) do
      [_, reason] -> {:error, "emulator console refused: #{String.trim(reason)}"}
      nil -> :ok
    end
  end

  # ── Rotation ──────────────────────────────────────────────────────────────

  @doc """
  Locks the display rotation to 0, 90, 180 or 270 degrees, or hands it back
  to the sensor with `:auto`. Waits until the default display reports the
  rotation (`:auto` returns the state after the command).
  """
  @spec rotate(String.t(), 0 | 90 | 180 | 270 | :auto, keyword()) ::
          {:ok, t()} | {:error, String.t()}
  def rotate(serial, degrees, opts \\ []) do
    with {:ok, args} <- rotate_command(degrees),
         {:ok, _} <- adb(serial, args) do
      if degrees == :auto,
        do: state(serial),
        else: await(serial, opts, "rotation #{degrees}", &(&1.rotation == degrees))
    end
  end

  @doc false
  @spec rotate_command(term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def rotate_command(:auto), do: {:ok, ["shell", "wm", "user-rotation", "free"]}

  def rotate_command(degrees) when degrees in [0, 90, 180, 270],
    do: {:ok, ["shell", "wm", "user-rotation", "lock", Integer.to_string(div(degrees, 90))]}

  def rotate_command(other),
    do: {:error, "rotation must be 0, 90, 180, 270 or auto, got #{inspect(other)}"}

  # ── Split screen ──────────────────────────────────────────────────────────

  @doc """
  Puts `package`'s running task into split screen next to another app.

  Launches the partner app (`:with`, default `#{@default_partner}`) so it is
  on top, then moves `package`'s task to the side stage (`:position`,
  `:right` (default; bottom in portrait) or `:left` (top)). The app must
  already be running. Waits until the app's task is visible and narrower or
  shorter than the display.
  """
  @spec split(String.t(), String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def split(serial, package, opts \\ []) do
    partner = Keyword.get(opts, :with, @default_partner)

    with {:ok, position} <- split_position(Keyword.get(opts, :position, :right)),
         {:ok, before} <- state(serial),
         {:ok, %{id: task_id}} <- require_task(before, package),
         {:ok, activity} <- launcher_activity(serial, partner),
         {:ok, _} <- adb(serial, ["shell", "am", "start", "-W", "-n", activity]),
         {:ok, _} <-
           adb(serial, wm_shell(["splitscreen", "moveToSideStage", "#{task_id}", position])) do
      await(serial, opts, "#{package} in split screen", &split?(&1, package))
    end
  end

  @doc """
  Takes `package` out of split screen, leaving it full screen. Waits until
  the app's task covers the display again.
  """
  @spec unsplit(String.t(), String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def unsplit(serial, package, opts \\ []) do
    with {:ok, before} <- state(serial),
         {:ok, %{id: task_id}} <- require_task(before, package),
         {:ok, _} <- adb(serial, wm_shell(["splitscreen", "exitSplitScreen", "#{task_id}"])) do
      await(serial, opts, "#{package} full screen", fn state ->
        match?(%{visible: true}, app_task(state, package)) and not split?(state, package)
      end)
    end
  end

  @doc false
  @spec split_position(term()) :: {:ok, String.t()} | {:error, String.t()}
  def split_position(:left), do: {:ok, "0"}
  def split_position(:right), do: {:ok, "1"}

  def split_position(other),
    do: {:error, "position must be :left or :right, got #{inspect(other)}"}

  @doc false
  @spec wm_shell([String.t()]) :: [String.t()]
  def wm_shell(args),
    do: ["shell", "dumpsys", "activity", "service", "SystemUIService", "WMShell" | args]

  defp require_task(state, package) do
    case app_task(state, package) do
      nil -> {:error, "#{package} has no task on the default display; launch the app first"}
      task -> {:ok, task}
    end
  end

  defp launcher_activity(serial, package) do
    args = [
      "shell",
      "cmd",
      "package",
      "resolve-activity",
      "--brief",
      "-c",
      "android.intent.category.LAUNCHER",
      package
    ]

    with {:ok, output} <- adb(serial, args) do
      case parse_resolved_activity(output) do
        nil -> {:error, "#{package} has no launcher activity on #{serial}"}
        activity -> {:ok, activity}
      end
    end
  end

  @doc false
  # `cmd package resolve-activity --brief` prints the priority line, then
  # `package/activity`, or "No activity found".
  @spec parse_resolved_activity(String.t()) :: String.t() | nil
  def parse_resolved_activity(output) do
    output
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&String.match?(&1, Regex.compile!("^[\\w.]+/[\\w.$]+$")))
  end

  # ── Size ──────────────────────────────────────────────────────────────────

  @doc """
  Overrides the default display's size to `{width, height}` pixels (in the
  display's natural orientation, as `wm size` takes it). Waits until the
  display reports it.
  """
  @spec resize(String.t(), {pos_integer(), pos_integer()}, keyword()) ::
          {:ok, t()} | {:error, String.t()}
  def resize(serial, {w, h} = size, opts \\ []) when w > 0 and h > 0 do
    with {:ok, _} <- adb(serial, ["shell", "wm", "size", "#{w}x#{h}"]) do
      await(serial, opts, "display size #{w}x#{h}", &size_settled?(&1, size))
    end
  end

  @doc "Removes a `resize/3` override. Waits until no override is reported."
  @spec reset_size(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def reset_size(serial, opts \\ []) do
    with {:ok, _} <- adb(serial, ["shell", "wm", "size", "reset"]) do
      await(serial, opts, "display size reset", &size_settled?(&1, nil))
    end
  end

  @doc false
  # `wm size` reports the override at once; the display (which is what the
  # app gets) follows, in either orientation.
  @spec size_settled?(t(), {pos_integer(), pos_integer()} | nil) :: boolean()
  def size_settled?(%__MODULE__{override_size: override} = state, size) do
    {w, h} = size || state.physical_size || {nil, nil}
    override == size and state.display_size in [{w, h}, {h, w}]
  end

  @doc """
  Turns a size spec into pixels for `resize/3`, given the current state:
  `"1200x1800"` (pixels), `"1200"` (width in pixels, physical height kept),
  `"600dp"` (width in dp at the current density, physical height kept).
  """
  @spec parse_size_spec(String.t(), t()) ::
          {:ok, {pos_integer(), pos_integer()}} | {:error, String.t()}
  def parse_size_spec(spec, %__MODULE__{} = state) do
    spec = String.trim(spec)

    cond do
      match = Regex.run(Regex.compile!("^(\\d+)x(\\d+)$"), spec) ->
        [_, w, h] = match
        positive({to_int(w), to_int(h)}, spec)

      match = Regex.run(Regex.compile!("^(\\d+)(dp)?$"), spec) ->
        width_spec(match, state, spec)

      true ->
        {:error, "size must be WIDTHxHEIGHT, WIDTH (pixels) or WIDTHdp, got #{inspect(spec)}"}
    end
  end

  defp width_spec(_match, %__MODULE__{physical_size: nil}, spec),
    do: {:error, "cannot resolve #{inspect(spec)}: the physical display size is unknown"}

  defp width_spec([_, w], %__MODULE__{physical_size: {_, h}}, spec),
    do: positive({to_int(w), h}, spec)

  defp width_spec([_, _w, "dp"], %__MODULE__{density: nil}, spec),
    do: {:error, "cannot resolve #{inspect(spec)}: the display density is unknown"}

  defp width_spec([_, w, "dp"], %__MODULE__{physical_size: {_, h}, density: dpi}, spec),
    do: positive({round(to_int(w) * dpi / 160), h}, spec)

  defp positive({w, h} = size, _spec) when w > 0 and h > 0, do: {:ok, size}
  defp positive(_size, spec), do: {:error, "size must be positive, got #{inspect(spec)}"}

  # ── External keyboard ─────────────────────────────────────────────────────

  @keyboard_name "Mob USB Keyboard"

  @doc """
  Connects a virtual USB keyboard to the device through Android's `uinput`
  shell command, as plugging one in would. Returns a handle for
  `detach_keyboard/1`; the keyboard is also disconnected when the calling
  process exits, since the handle is a port it owns.

  Waits until the input service lists the keyboard as an external,
  alphabetic keyboard. On a device without a hardware keyboard, the
  configuration changes from `nokeys` to `qwerty` and the soft keyboard stops
  showing by default (Settings → "Show on-screen keyboard" overrides that).
  """
  @spec attach_keyboard(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def attach_keyboard(serial, opts \\ []) do
    with {:ok, adb} <- adb_path() do
      port =
        Port.open({:spawn_executable, adb}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["-s", serial, "shell", "uinput", "-"]
        ])

      Port.command(port, keyboard_register_json() <> "\n")
      handle = %{serial: serial, port: port, name: @keyboard_name}

      case await_input(serial, opts, "keyboard attached", &keyboard_listed?/1) do
        :ok ->
          {:ok, handle}

        error ->
          close_port(port)
          error
      end
    end
  end

  @doc """
  Disconnects a keyboard from `attach_keyboard/2` and waits until the input
  service no longer lists it.
  """
  @spec detach_keyboard(map(), keyword()) :: :ok | {:error, String.t()}
  def detach_keyboard(%{serial: serial, port: port}, opts \\ []) do
    close_port(port)
    await_input(serial, opts, "keyboard detached", &(not keyboard_listed?(&1)))
  end

  @doc false
  # `uinput -` reads JSON commands on stdin: register an EV_KEY device that
  # can send every key from KEY_ESC (1) to KEY_COMPOSE (127), which the
  # input service classifies as an alphabetic keyboard.
  @spec keyboard_register_json() :: String.t()
  def keyboard_register_json do
    keys = Enum.map_join(1..127, ",", &Integer.to_string/1)

    ~s({"id":1,"command":"register","name":"#{@keyboard_name}","vid":6353,"pid":43981,) <>
      ~s("bus":"usb","configuration":[{"type":"UI_SET_EVBIT","data":[1]},) <>
      ~s({"type":"UI_SET_KEYBIT","data":[#{keys}]}]})
  end

  @doc false
  # `dumpsys input`: the device's entry, and its classes line.
  @spec keyboard_listed?(String.t()) :: boolean()
  def keyboard_listed?(dumpsys_input) do
    Regex.match?(
      Regex.compile!("\\d+: #{@keyboard_name}\\s*\\n\\s*Classes: [^\\n]*KEYBOARD[^\\n]*EXTERNAL"),
      dumpsys_input
    )
  end

  defp await_input(serial, opts, what, done?) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 20_000)
    poll_input(serial, deadline, what, done?)
  end

  defp poll_input(serial, deadline, what, done?) do
    with {:ok, output} <- adb(serial, ["shell", "dumpsys", "input"]) do
      cond do
        done?.(output) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          {:error, "#{what} did not take effect on #{serial}"}

        true ->
          Process.sleep(300)
          poll_input(serial, deadline, what, done?)
      end
    end
  end

  defp close_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  # ── Plumbing ──────────────────────────────────────────────────────────────

  defp await(serial, opts, what, done?) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 20_000)
    poll(serial, deadline, what, done?)
  end

  defp poll(serial, deadline, what, done?) do
    case state(serial) do
      {:ok, state} ->
        cond do
          done?.(state) and config_current?(state) and tasks_within_display?(state) ->
            {:ok, state}

          System.monotonic_time(:millisecond) >= deadline ->
            {:error,
             "#{what} did not take effect on #{serial}; device reports #{describe(state)}"}

          true ->
            Process.sleep(300)
            poll(serial, deadline, what, done?)
        end

      error ->
        error
    end
  end

  @doc false
  # The display's configuration (what apps receive) is updated after its
  # size: until its dp size matches the pixel size at the current density,
  # apps have not seen the change yet.
  @spec config_current?(t()) :: boolean()
  def config_current?(%__MODULE__{
        display_size: {w, h},
        density: dpi,
        screen_dp: %{w: wdp, h: hdp}
      })
      when is_integer(dpi) do
    abs(wdp - round(w * 160 / dpi)) <= 1 and abs(hdp - round(h * 160 / dpi)) <= 1
  end

  def config_current?(%__MODULE__{}), do: true

  @doc false
  # Task bounds lag a display change too; a visible task reaching past the
  # display still has its old bounds.
  @spec tasks_within_display?(t()) :: boolean()
  def tasks_within_display?(%__MODULE__{display_size: {w, h}, tasks: tasks}) do
    Enum.all?(tasks, fn
      %{visible: true, display: 0, bounds: {l, t, r, b}} ->
        l >= 0 and t >= 0 and r <= w and b <= h

      _ ->
        true
    end)
  end

  def tasks_within_display?(%__MODULE__{}), do: true

  @doc """
  One line describing a state, for logs and errors.
  """
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{} = s) do
    dp =
      case s.screen_dp do
        %{sw: sw, w: w, h: h} -> "sw#{sw}dp #{w}x#{h}dp"
        nil -> "?dp"
      end

    override = if s.override_size, do: " (override #{size_str(s.override_size)})", else: ""

    "posture #{s.posture || "?"}, rotation #{s.rotation || "?"}, " <>
      "display #{size_str(s.display_size)}#{override}, #{dp}, #{s.orientation || "?"}"
  end

  defp size_str({w, h}), do: "#{w}x#{h}"
  defp size_str(nil), do: "?"

  defp adb(serial, args) do
    with {:ok, adb} <- adb_path() do
      case System.cmd(adb, ["-s", serial | args], stderr_to_stdout: true) do
        {output, 0} -> {:ok, output}
        {output, _} -> {:error, "adb #{Enum.join(args, " ")} failed: #{String.trim(output)}"}
      end
    end
  end

  defp adb_path do
    case System.find_executable("adb") do
      nil -> {:error, "adb not found on PATH"}
      adb -> {:ok, adb}
    end
  end

  defp capture_size(text, pattern) do
    case Regex.run(Regex.compile!(pattern), text) do
      [_, w, h] -> {to_int(w), to_int(h)}
      _ -> nil
    end
  end

  defp capture_int(text, pattern) do
    case Regex.run(Regex.compile!(pattern), text) do
      [_, n] -> to_int(n)
      _ -> nil
    end
  end

  defp to_int(s), do: String.to_integer(s)
end
