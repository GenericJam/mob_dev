defmodule MobDev.Adaptive do
  @moduledoc """
  Drives the configuration changes of Google's adaptive-app quality tests on
  a booted Android device from the host: fold, unfold and half-open a
  foldable emulator, rotate, enter and leave split screen, resize the
  display, and plug in a USB keyboard.

  Backs `mix mob.adaptive`, and is meant to be called from tests and agents
  too: every function takes an adb serial and returns `{:ok, state}` (or
  `:ok`) or `{:error, reason}`. Needs Android 12 (API 31) or newer, for the
  device-state service.

  Each control checks its effect, not adb's exit code: after issuing the
  command it re-reads the device (`state/2`) until WindowManager shows the
  change, and returns an error naming what it saw when it does not within
  `:timeout` milliseconds (default 20 000). The timeout bounds the whole
  call, adb included: an adb that does not answer is killed when the time is
  up. "Shows the change" means the device-state service, the default
  display's rotation, size and configuration, and the task bounds; it does
  not mean the app has finished handling the change or drawn its new layout.

  What each control uses, and what it waits for:

    * `fold/2`, `unfold/2`, `half_open/2` — emulator console `fold`, `unfold`,
      `posture 2` (`adb emu` exits 0 on a `KO:` reply, so the reply is
      parsed); the committed device state becomes `CLOSED`, `OPENED`,
      `HALF_OPENED` and the default display has moved screen. Emulators only.
    * `rotate/3` — `wm user-rotation lock N`; the default display reports the
      rotation. `:auto` runs `wm user-rotation free` and waits until the
      rotation is reported free.
    * `split/3`, `unsplit/3` — the WM Shell's `splitscreen moveToSideStage`
      and `exitSplitScreen`; the app's and the partner's tasks are both in
      split bounds with the app on the requested side, or the app's task
      has the full display back.
    * `resize/3`, `reset_size/2` — `wm size WxH` and `wm size reset`; the
      default display's size becomes WxH. This resizes the whole display,
      which the app sees as a window resize (new
      `screenWidthDp`/`smallestScreenWidthDp`); it is not a freeform window.
      A resize that does not take effect puts the previous size back, within
      the same timeout.
    * `attach_keyboard/2`, `detach_keyboard/2` — a virtual USB keyboard
      through the `uinput` shell command; the input service lists it as an
      external keyboard, then stops listing it.

  Options every control takes: `:timeout`, and for tests `:runner` (called
  with the full adb argv, `-s serial` included, and the milliseconds left;
  returns `{:ok, output}` or `{:error, reason}`), `:clock` (milliseconds) and
  `:sleep`.
  """

  @separator "@@MOB@@"

  @probes [
    {:device_state, "cmd device_state state"},
    {:wm_size, "wm size"},
    {:wm_density, "wm density"},
    {:user_rotation, "wm user-rotation"},
    {:displays, "dumpsys window displays"},
    {:stacks, "am stack list"}
  ]

  # Each probe is followed by a marker carrying its exit status, so a probe
  # that fails is seen as failed instead of as an empty section.
  @state_script Enum.map_join(@probes, "; ", fn {_, cmd} ->
                  ~s(#{cmd}; echo "#{@separator} $?")
                end)

  @posture_names %{
    "CLOSED" => :closed,
    "HALF_OPENED" => :half_opened,
    "OPENED" => :opened,
    "REAR_DISPLAY_MODE" => :rear_display,
    "CONCURRENT_INNER_DEFAULT" => :concurrent_inner_default,
    "DEFAULT" => :default
  }

  @default_partner "com.android.settings"
  @default_timeout 20_000
  @poll_interval 300

  defstruct [
    :posture,
    :rotation,
    :user_rotation,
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
          bounds: {integer(), integer(), integer(), integer()},
          visible: boolean()
        }

  @type t :: %__MODULE__{
          posture: atom() | String.t(),
          rotation: 0 | 90 | 180 | 270,
          user_rotation: :free | {:lock, 0 | 90 | 180 | 270},
          display_size: {pos_integer(), pos_integer()},
          physical_size: {pos_integer(), pos_integer()},
          override_size: {pos_integer(), pos_integer()} | nil,
          density: pos_integer(),
          screen_dp: %{sw: integer(), w: integer(), h: integer()},
          orientation: :portrait | :landscape | nil,
          tasks: [task_info()]
        }

  # ── State ─────────────────────────────────────────────────────────────────

  @doc """
  Reads the default display's posture, rotation (and whether it is locked),
  size, density and configuration, and the activity tasks, in one
  `adb shell` call.

  `posture` is the device-state service's committed state: `:opened`,
  `:half_opened`, `:closed`, `:rear_display`, or `:default` on a device with
  no fold states (a tablet, or a foldable profile the system image has no
  device-state configuration for).

  A probe that fails, or output missing any of these, is an error.
  """
  @spec state(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def state(serial, opts \\ []), do: serial |> context(opts) |> snapshot()

  @doc false
  @spec state_script() :: String.t()
  def state_script, do: @state_script

  @doc false
  @spec parse_state(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse_state(output) do
    with {:ok, sections} <- split_sections(output) do
      display = display_section(sections.displays, 0)

      state = %__MODULE__{
        posture: parse_posture(sections.device_state),
        physical_size: capture_size(sections.wm_size, "Physical size: (\\d+)x(\\d+)"),
        override_size: capture_size(sections.wm_size, "Override size: (\\d+)x(\\d+)"),
        density:
          capture_int(sections.wm_density, "Override density: (\\d+)") ||
            capture_int(sections.wm_density, "Physical density: (\\d+)"),
        user_rotation: parse_user_rotation(sections.user_rotation),
        display_size: capture_size(display, " cur=(\\d+)x(\\d+)"),
        rotation: capture_int(display, "mDisplayRotation=ROTATION_(\\d+)"),
        screen_dp: parse_screen_dp(display),
        orientation: parse_orientation(display),
        tasks: parse_stack_list(sections.stacks)
      }

      require_complete(state)
    end
  end

  defp split_sections(output) do
    parts =
      Regex.scan(
        Regex.compile!("(.*?)#{@separator} (\\d+)\\r?\\n?", "s"),
        String.replace(output, "\r\n", "\n")
      )

    names = Enum.map(@probes, &elem(&1, 0))

    cond do
      length(parts) != length(@probes) ->
        {:error, "incomplete state probe: #{length(parts)} of #{length(@probes)} sections"}

      failed = Enum.find(Enum.zip(@probes, parts), fn {_, [_, _, status]} -> status != "0" end) ->
        {{_, cmd}, [_, body, status]} = failed
        {:error, "`#{cmd}` exited #{status}: #{String.trim(body)}"}

      true ->
        {:ok, Map.new(Enum.zip(names, Enum.map(parts, fn [_, body, _] -> body end)))}
    end
  end

  @required [
    :posture,
    :physical_size,
    :density,
    :user_rotation,
    :display_size,
    :rotation,
    :screen_dp
  ]

  # A device always has root tasks (the launcher's at least), so a stack
  # list without any is output that did not parse, not an empty screen.
  defp require_complete(state) do
    missing =
      Enum.filter(@required, &is_nil(Map.fetch!(state, &1))) ++
        if(state.tasks == [], do: [:tasks], else: [])

    case missing do
      [] -> {:ok, state}
      missing -> {:error, "state probe output has no #{Enum.join(missing, ", ")}"}
    end
  end

  @doc false
  @spec parse_posture(String.t()) :: atom() | String.t() | nil
  def parse_posture(output) do
    case Regex.run(Regex.compile!("Committed state: DeviceState\\{[^}]*name='([A-Z_]+)'"), output) do
      [_, name] -> Map.get(@posture_names, name, name)
      _ -> nil
    end
  end

  @doc false
  # `wm user-rotation` prints `free` or `lock N` (N a quarter-turn index).
  @spec parse_user_rotation(String.t()) :: :free | {:lock, 0 | 90 | 180 | 270} | nil
  def parse_user_rotation(output) do
    case String.trim(output) do
      "free" -> :free
      "lock " <> n when n in ["0", "1", "2", "3"] -> {:lock, String.to_integer(n) * 90}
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
    ctx = context(serial, opts)

    with :ok <- require_emulator(serial),
         {:ok, before} <- snapshot(ctx),
         :ok <- require_foldable(before),
         {:ok, reply} <- call(ctx, posture_command(target)),
         :ok <- parse_emu_reply(reply) do
      await(ctx, "posture #{target}", &posture_settled?(&1, before, target))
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
  Locks the display rotation to 0, 90, 180 or 270 degrees and waits until
  the default display reports it, or hands rotation back to the sensor with
  `:auto` and waits until `wm user-rotation` reports it free.
  """
  @spec rotate(String.t(), 0 | 90 | 180 | 270 | :auto, keyword()) ::
          {:ok, t()} | {:error, String.t()}
  def rotate(serial, degrees, opts \\ []) do
    ctx = context(serial, opts)

    with {:ok, args} <- rotate_command(degrees),
         {:ok, _} <- call(ctx, args) do
      await(ctx, "rotation #{degrees}", &rotation_settled?(&1, degrees))
    end
  end

  @doc false
  @spec rotate_command(term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def rotate_command(:auto), do: {:ok, ["shell", "wm", "user-rotation", "free"]}

  def rotate_command(degrees) when degrees in [0, 90, 180, 270],
    do: {:ok, ["shell", "wm", "user-rotation", "lock", Integer.to_string(div(degrees, 90))]}

  def rotate_command(other),
    do: {:error, "rotation must be 0, 90, 180, 270 or auto, got #{inspect(other)}"}

  @doc false
  @spec rotation_settled?(t(), 0 | 90 | 180 | 270 | :auto) :: boolean()
  def rotation_settled?(%__MODULE__{user_rotation: lock}, :auto), do: lock == :free

  def rotation_settled?(%__MODULE__{rotation: rotation, user_rotation: lock}, degrees),
    do: rotation == degrees and lock == {:lock, degrees}

  # ── Split screen ──────────────────────────────────────────────────────────

  @doc """
  Puts `package`'s running task into split screen next to another app.

  Launches the partner app (`:with`, default `#{@default_partner}`) so it is
  on top, then moves `package`'s task to the side stage (`:position`,
  `:right` (default; bottom in portrait) or `:left` (top)). The app must
  already be running. Waits until the app and the partner are both visible
  in split bounds, the app on the requested side.
  """
  @spec split(String.t(), String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def split(serial, package, opts \\ []) do
    ctx = context(serial, opts)
    partner = Keyword.get(opts, :with, @default_partner)

    with {:ok, position} <- split_position(Keyword.get(opts, :position, :right)),
         {:ok, before} <- snapshot(ctx),
         {:ok, %{id: task_id}} <- require_task(before, package),
         {:ok, activity} <- launcher_activity(ctx, partner),
         {:ok, _} <- call(ctx, ["shell", "am", "start", "-W", "-n", activity]),
         {:ok, _} <-
           call(ctx, wm_shell(["splitscreen", "moveToSideStage", "#{task_id}", position])) do
      await(ctx, "#{package} in split screen", &split_settled?(&1, package, partner, position))
    end
  end

  @doc """
  Takes `package` out of split screen, leaving it full screen. Waits until
  the app's task covers the display again.
  """
  @spec unsplit(String.t(), String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def unsplit(serial, package, opts \\ []) do
    ctx = context(serial, opts)

    with {:ok, before} <- snapshot(ctx),
         {:ok, %{id: task_id}} <- require_task(before, package),
         {:ok, _} <- call(ctx, wm_shell(["splitscreen", "exitSplitScreen", "#{task_id}"])) do
      await(ctx, "#{package} full screen", fn state ->
        match?(%{visible: true}, app_task(state, package)) and not split?(state, package)
      end)
    end
  end

  @doc false
  # Split is done when the app and the partner are both visible in split
  # bounds, and the app is on the requested side: position "0" (left or
  # top) starts at the display's origin, "1" (right or bottom) does not.
  @spec split_settled?(t(), String.t(), String.t(), String.t()) :: boolean()
  def split_settled?(%__MODULE__{} = state, package, partner, position) do
    with true <- split?(state, package) and split?(state, partner),
         %{bounds: {l, t, _, _}} <- app_task(state, package) do
      at_origin? = l == 0 and t == 0
      if position == "0", do: at_origin?, else: not at_origin?
    else
      _ -> false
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

  defp launcher_activity(ctx, package) do
    args =
      ~w(shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER) ++
        [package]

    with {:ok, output} <- call(ctx, args) do
      case parse_resolved_activity(output) do
        nil -> {:error, "#{package} has no launcher activity on #{ctx.serial}"}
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

  When it does not take effect, the size the display had before (its
  previous override, or none) is put back, within the same `:timeout` (the
  last quarter of it, at most 5 s, is kept for that), and the error says
  whether that worked; if it did not, it names the command that does.
  """
  @spec resize(String.t(), {pos_integer(), pos_integer()}, keyword()) ::
          {:ok, t()} | {:error, String.t()}
  def resize(serial, {w, h} = size, opts \\ []) when w > 0 and h > 0 do
    ctx = context(serial, opts)
    # The rollback runs inside the same timeout: the resize itself may use
    # all but the last quarter (at most 5 s) of it.
    reserve = min(div(ctx.timeout, 4), 5_000)
    attempt = %{ctx | deadline: ctx.deadline - reserve, timeout: ctx.timeout - reserve}

    with {:ok, before} <- snapshot(attempt) do
      result =
        with {:ok, _} <- call(attempt, ["shell", "wm", "size", "#{w}x#{h}"]) do
          await(attempt, "display size #{w}x#{h}", &size_settled?(&1, size))
        end

      case result do
        {:ok, state} ->
          {:ok, state}

        {:error, reason} ->
          {:error, reason <> "; " <> restore_size(ctx, before.override_size)}
      end
    end
  end

  @doc """
  Removes a `resize/3` override. Waits until no override is reported; on
  failure the error names the command that removes it.
  """
  @spec reset_size(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def reset_size(serial, opts \\ []) do
    ctx = context(serial, opts)

    result =
      with {:ok, _} <- call(ctx, ["shell", "wm", "size", "reset"]) do
        await(ctx, "display size reset", &size_settled?(&1, nil))
      end

    case result do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:error, reason <> "; " <> recovery_hint(serial, nil)}
    end
  end

  # A failed resize must not leave the override it set behind. It runs in
  # what is left of the resize's timeout.
  defp restore_size(ctx, previous) do
    args =
      case previous do
        nil -> ["shell", "wm", "size", "reset"]
        {w, h} -> ["shell", "wm", "size", "#{w}x#{h}"]
      end

    with {:ok, _} <- call(ctx, args),
         {:ok, _} <- await(ctx, "display size restore", &size_settled?(&1, previous)) do
      "put the previous display size back"
    else
      {:error, _} -> recovery_hint(ctx.serial, previous)
    end
  end

  @doc false
  @spec recovery_hint(String.t(), {pos_integer(), pos_integer()} | nil) :: String.t()
  def recovery_hint(serial, nil),
    do:
      "the display may keep the override; run `adb -s #{MobDev.Device.cli_id(serial)} shell wm size reset`"

  def recovery_hint(serial, {w, h}),
    do:
      "the display may keep the override; run `adb -s #{MobDev.Device.cli_id(serial)} shell wm size #{w}x#{h}`"

  @doc false
  # `wm size` reports the override at once; the display follows, in either
  # orientation.
  @spec size_settled?(t(), {pos_integer(), pos_integer()} | nil) :: boolean()
  def size_settled?(%__MODULE__{override_size: override} = state, size) do
    {w, h} = size || state.physical_size
    override == size and state.display_size in [{w, h}, {h, w}]
  end

  @doc """
  Turns a size spec into pixels for `resize/3`, given the current state:
  `"1200x1800"` (pixels), `"1200"` (width in pixels, physical height kept),
  `"600dp"` (width in dp at the current density, physical height kept).
  """
  @spec parse_size_spec(String.t(), t()) ::
          {:ok, {pos_integer(), pos_integer()}} | {:error, String.t()}
  def parse_size_spec(spec, %__MODULE__{physical_size: {_, h}, density: dpi}) do
    spec = String.trim(spec)

    cond do
      match = Regex.run(Regex.compile!("^(\\d+)x(\\d+)$"), spec) ->
        [_, w, h] = match
        positive({to_int(w), to_int(h)}, spec)

      # Integer rounding (half up), not round/1 of a float: a width too large
      # for a float raised ArithmeticError instead of an error (MOB-639).
      match = Regex.run(Regex.compile!("^(\\d+)dp$"), spec) ->
        positive({div(to_int(Enum.at(match, 1)) * dpi + 80, 160), h}, spec)

      match = Regex.run(Regex.compile!("^(\\d+)$"), spec) ->
        positive({to_int(Enum.at(match, 1)), h}, spec)

      true ->
        {:error, "size must be WIDTHxHEIGHT, WIDTH (pixels) or WIDTHdp, got #{inspect(spec)}"}
    end
  end

  defp positive({w, h} = size, _spec) when w > 0 and h > 0, do: {:ok, size}
  defp positive(_size, spec), do: {:error, "size must be positive, got #{inspect(spec)}"}

  # ── External keyboard ─────────────────────────────────────────────────────

  @keyboard_name "Mob USB Keyboard"

  @doc """
  Connects a virtual USB keyboard to the device through Android's `uinput`
  shell command, as plugging one in would. Returns a handle for
  `detach_keyboard/2`; with the default `:spawn` the handle is a port owned
  by the caller, so the keyboard is also disconnected when the caller exits.

  Waits until the input service lists the keyboard as an external,
  alphabetic keyboard. On a device without a hardware keyboard the
  configuration changes from `nokeys` to `qwerty`.

  `:spawn` (for tests) is called with the adb argv and returns
  `%{send: fun(data), close: fun()}`.
  """
  @spec attach_keyboard(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def attach_keyboard(serial, opts \\ []) do
    ctx = context(serial, opts)
    spawn = Keyword.get(opts, :spawn, &spawn_stream/1)

    with {:ok, stream} <- spawn.(["-s", serial, "shell", "uinput", "-"]) do
      stream.send.(keyboard_register_json() <> "\n")

      case await_input(ctx, "keyboard attached", &keyboard_listed?/1) do
        :ok ->
          {:ok, %{serial: serial, stream: stream, name: @keyboard_name}}

        error ->
          stream.close.()
          error
      end
    end
  end

  @doc """
  Disconnects a keyboard from `attach_keyboard/2` and waits until the input
  service no longer lists it.
  """
  @spec detach_keyboard(map(), keyword()) :: :ok | {:error, String.t()}
  def detach_keyboard(%{serial: serial, stream: stream}, opts \\ []) do
    stream.close.()
    await_input(context(serial, opts), "keyboard detached", &(not keyboard_listed?(&1)))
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

  defp await_input(ctx, what, done?) do
    poll(ctx, what, fn ->
      case call(ctx, ["shell", "dumpsys", "input"]) do
        {:ok, output} -> if done?.(output), do: {:done, :ok}, else: {:wait, "not yet"}
        {:error, reason} -> {:wait, reason}
      end
    end)
  end

  defp spawn_stream(argv) do
    with {:ok, adb} <- adb_path() do
      port =
        Port.open({:spawn_executable, adb}, [:binary, :exit_status, :stderr_to_stdout, args: argv])

      {:ok, %{send: &Port.command(port, &1), close: fn -> close_port(port) end}}
    end
  end

  # ── Waiting ───────────────────────────────────────────────────────────────

  defp await(ctx, what, done?) do
    poll(ctx, what, fn ->
      case snapshot(ctx) do
        {:ok, state} ->
          if done?.(state) and config_current?(state) and tasks_within_display?(state),
            do: {:done, {:ok, state}},
            else: {:wait, "device reports #{describe(state)}"}

        {:error, reason} ->
          {:wait, reason}
      end
    end)
  end

  # Runs `check` until it is done or the call's deadline passes. A probe
  # that fails is retried (the device may be mid-transition) but never
  # counts as done; the last thing seen goes in the timeout error.
  defp poll(ctx, what, check, seen \\ "nothing read before the deadline") do
    if ctx.now.() >= ctx.deadline do
      {:error, "#{what} did not take effect on #{ctx.serial} within #{ctx.timeout} ms; #{seen}"}
    else
      case check.() do
        {:done, result} ->
          result

        {:wait, seen} ->
          ctx.sleep.(min(@poll_interval, max(ctx.deadline - ctx.now.(), 0)))
          poll(ctx, what, check, seen)
      end
    end
  end

  @doc false
  # WindowManager updates the display's configuration after its size: until
  # its dp size matches the pixel size at the current density, the display's
  # configuration has not caught up. (This is WindowManager's view, not
  # proof that the app has handled the change.)
  @spec config_current?(t()) :: boolean()
  def config_current?(%__MODULE__{
        display_size: {w, h},
        density: dpi,
        screen_dp: %{w: wdp, h: hdp}
      }) do
    abs(wdp - round(w * 160 / dpi)) <= 1 and abs(hdp - round(h * 160 / dpi)) <= 1
  end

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

  @doc """
  One line describing a state, for logs and errors.
  """
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{} = s) do
    %{sw: sw, w: w, h: h} = s.screen_dp
    override = if s.override_size, do: " (override #{size_str(s.override_size)})", else: ""
    lock = if s.user_rotation == :free, do: "", else: " (locked)"

    "posture #{s.posture}, rotation #{s.rotation}#{lock}, " <>
      "display #{size_str(s.display_size)}#{override}, sw#{sw}dp #{w}x#{h}dp, #{s.orientation || "?"}"
  end

  defp size_str({w, h}), do: "#{w}x#{h}"

  # ── adb ───────────────────────────────────────────────────────────────────

  defp context(serial, opts) do
    now = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    %{
      serial: serial,
      run: Keyword.get(opts, :runner, &run_adb/2),
      now: now,
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
      timeout: timeout,
      deadline: now.() + timeout
    }
  end

  defp snapshot(ctx) do
    with {:ok, output} <- call(ctx, ["shell", @state_script]), do: parse_state(output)
  end

  # Every adb call gets what is left of the control's deadline.
  defp call(ctx, args) do
    remaining = ctx.deadline - ctx.now.()

    if remaining <= 0,
      do: {:error, "timed out after #{ctx.timeout} ms talking to #{ctx.serial}"},
      else: ctx.run.(["-s", ctx.serial | args], remaining)
  end

  defp run_adb(argv, timeout_ms) do
    with {:ok, adb} <- adb_path(), do: run_tool(adb, argv, timeout_ms)
  end

  @doc false
  # `run_with_timeout/3` as the controls take it: `{:ok, output}` on exit 0,
  # `{:error, why}` on any other exit or when the time is up.
  @spec run_tool(String.t(), [String.t()], non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  def run_tool(exe, argv, timeout_ms) do
    command = Enum.join([Path.basename(exe) | argv], " ")

    case run_with_timeout(exe, argv, timeout_ms) do
      {:timeout, :killed} ->
        {:error, "#{command} did not answer within #{timeout_ms} ms"}

      {:timeout, kill_failure} ->
        {:error,
         "#{command} did not answer within #{timeout_ms} ms and could not be killed: " <>
           kill_failure}

      {output, 0} ->
        {:ok, output}

      {output, status} ->
        {:error, "#{command} exited #{status}: #{String.trim(output)}"}
    end
  end

  @doc false
  # Runs `exe` with `args` and returns `{output, exit_status}`, or
  # `{:timeout, kill}` after killing it when it has not exited within
  # `timeout_ms`; `kill` is `:killed` or why it could not be killed. The
  # deadline is checked on every message, so a process that keeps writing
  # cannot hold the call past it.
  @spec run_with_timeout(String.t(), [String.t()], non_neg_integer()) ::
          {String.t(), integer()} | {:timeout, :killed | String.t()}
  def run_with_timeout(exe, args, timeout_ms) do
    port =
      Port.open({:spawn_executable, exe}, [:binary, :exit_status, :stderr_to_stdout, args: args])

    collect(port, [], System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp collect(port, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:timeout, kill_port(port)}
    else
      receive do
        {^port, {:data, data}} -> collect(port, [acc | data], deadline)
        {^port, {:exit_status, status}} -> {IO.iodata_to_binary(acc), status}
      after
        remaining -> {:timeout, kill_port(port)}
      end
    end
  end

  # A process that exits on its own between the deadline and the kill makes
  # `kill` fail on a pid that is already gone; its exit status in the mailbox
  # says so, and it counts as killed.
  defp kill_port(port) do
    result =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> kill_os_pid(Integer.to_string(pid))
        nil -> :killed
      end

    close_port(port)
    exited? = flush_port(port, false)
    if exited?, do: :killed, else: result
  end

  defp kill_os_pid(pid) do
    {exe, args} = kill_command(:os.type(), pid)

    case System.find_executable(exe) do
      nil ->
        "no `#{exe}` to kill pid #{pid} with"

      path ->
        case System.cmd(path, args, stderr_to_stdout: true) do
          {_, 0} -> :killed
          {output, status} -> "`#{exe}` exited #{status}: #{String.trim(output)}"
        end
    end
  end

  @doc false
  @spec kill_command({atom(), atom()}, String.t()) :: {String.t(), [String.t()]}
  def kill_command({:win32, _}, pid), do: {"taskkill", ["/F", "/T", "/PID", pid]}
  def kill_command(_unix, pid), do: {"kill", ["-9", pid]}

  defp flush_port(port, exited?) do
    receive do
      {^port, {:exit_status, _}} -> flush_port(port, true)
      {^port, _} -> flush_port(port, exited?)
    after
      0 -> exited?
    end
  end

  # The port can exit between the check and the close.
  defp close_port(port) do
    if Port.info(port), do: :erlang.port_close(port)
    :ok
  catch
    :error, :badarg -> :ok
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
