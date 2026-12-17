defmodule MobDev.AdaptiveFlowTest do
  # The controls end to end against a scripted adb: which commands go to
  # which serial, what is waited for, and what happens on timeouts, failed
  # probes and failed resizes. Snapshots are the real fixtures, edited only
  # to stage a transition.
  use ExUnit.Case, async: true

  alias MobDev.Adaptive

  @fixtures Path.expand("../fixtures/adaptive", __DIR__)
  @serial "emulator-5554"
  @clock_pkg "com.google.android.deskclock"

  defp raw(name), do: File.read!(Path.join(@fixtures, name))

  # A fake device: `script` maps an adb argv (without `-s serial`) to a
  # reply; the state probe replies come from `snapshots`, one per poll, the
  # last repeating. The clock only moves when the code sleeps.
  defp device(snapshots, script \\ fn _ -> {:ok, ""} end) do
    {:ok, agent} = Agent.start_link(fn -> %{now: 0, snapshots: snapshots, calls: []} end)
    test = self()
    state_script = Adaptive.state_script()

    runner = fn ["-s", serial | args], remaining ->
      send(test, {:adb, serial, args, remaining})
      Agent.update(agent, &%{&1 | calls: &1.calls ++ [args]})

      case args do
        ["shell", ^state_script] ->
          Agent.get_and_update(agent, fn
            %{snapshots: [only]} = s -> {{:ok, only}, s}
            %{snapshots: [next | rest]} = s -> {{:ok, next}, %{s | snapshots: rest}}
          end)

        other ->
          script.(other)
      end
    end

    opts = [
      runner: runner,
      clock: fn -> Agent.get(agent, & &1.now) end,
      sleep: fn ms -> Agent.update(agent, &%{&1 | now: &1.now + ms}) end,
      timeout: 2_000
    ]

    {opts, fn -> Agent.get(agent, & &1.calls) end}
  end

  defp commands(calls), do: Enum.reject(calls, &(&1 == ["shell", Adaptive.state_script()]))

  describe "state/2" do
    test "one probe call scoped to the serial, even one with spaces" do
      {opts, _} = device([raw("api36_pixel_fold_opened.txt")])
      assert {:ok, %Adaptive{posture: :opened}} = Adaptive.state("my device", opts)
      assert_received {:adb, "my device", ["shell", _script], 2_000}
    end

    test "a probe that exits non-zero is an error, not an empty field" do
      broken =
        String.replace(
          raw("api36_pixel_fold_opened.txt"),
          "Physical density: 420\n@@MOB@@ 0",
          "Physical density: 420\n@@MOB@@ 255",
          global: false
        )

      {opts, _} = device([broken])
      assert {:error, "`wm density` exited 255" <> _} = Adaptive.state(@serial, opts)
    end

    test "output cut short is an error" do
      [head | _] = String.split(raw("api36_pixel_fold_opened.txt"), "dumpsys", parts: 2)
      {opts, _} = device([head])
      assert {:error, "incomplete state probe: " <> _} = Adaptive.state(@serial, opts)
    end

    test "a display section without display 0 is an error, not a ready state" do
      no_display_0 =
        String.replace(
          raw("api36_pixel_fold_opened.txt"),
          "Display: mDisplayId=0",
          "Display: mDisplayId=7"
        )

      {opts, _} = device([no_display_0])
      assert {:error, "state probe output has no " <> missing} = Adaptive.state(@serial, opts)
      assert missing =~ "display_size"
    end
  end

  describe "a stack list that did not parse" do
    test "is an error, so task bounds are never skipped" do
      empty_stacks =
        Regex.replace(
          Regex.compile!("(@@MOB@@ 0\n)[^@]*(@@MOB@@ 0\n?)$"),
          raw("api36_pixel_fold_opened.txt"),
          "\\1\\2"
        )

      {opts, _} = device([empty_stacks])
      assert {:error, "state probe output has no tasks"} = Adaptive.state(@serial, opts)
    end

    test "never counts as settled while waiting" do
      empty_stacks =
        Regex.replace(
          Regex.compile!("(@@MOB@@ 0\n)[^@]*(@@MOB@@ 0\n?)$"),
          raw("api36_pixel_fold_rotated_locked.txt"),
          "\\1\\2"
        )

      {opts, _} = device([raw("api36_pixel_fold_opened.txt"), empty_stacks])
      assert {:error, message} = Adaptive.rotate(@serial, 90, opts)
      assert message =~ "has no tasks"
    end
  end

  describe "rotate/3" do
    test "locks the rotation and waits until the display reports it" do
      {opts, calls} =
        device([
          raw("api36_pixel_fold_opened.txt"),
          raw("api36_pixel_fold_opened.txt"),
          raw("api36_pixel_fold_rotated_locked.txt")
        ])

      assert {:ok, %Adaptive{rotation: 90, user_rotation: {:lock, 90}}} =
               Adaptive.rotate(@serial, 90, opts)

      assert commands(calls.()) == [~w(shell wm user-rotation lock 1)]
      assert [_, _, _, _] = calls.()
    end

    test ":auto waits until the rotation is reported free" do
      {opts, _} =
        device([raw("api36_pixel_fold_rotated_locked.txt"), raw("api36_pixel_fold_opened.txt")])

      assert {:ok, %Adaptive{user_rotation: :free}} = Adaptive.rotate(@serial, :auto, opts)
    end

    test ":auto fails when the lock stays, though adb exited 0" do
      {opts, _} = device([raw("api36_pixel_fold_rotated_locked.txt")])
      assert {:error, message} = Adaptive.rotate(@serial, :auto, opts)
      assert message =~ "rotation auto did not take effect on emulator-5554 within 2000 ms"
      assert message =~ "(locked)"
    end
  end

  describe "the timeout bounds the whole call" do
    test "each adb call gets what is left, and none starts after the deadline" do
      {opts, calls} = device([raw("api36_pixel_fold_opened.txt")])
      assert {:error, _} = Adaptive.rotate(@serial, 90, opts)

      remaining = for {:adb, _, _, ms} <- flush(), do: ms
      assert hd(remaining) == 2_000
      assert remaining == Enum.sort(remaining, :desc)
      assert Enum.all?(remaining, &(&1 > 0))
      assert Enum.count_until(calls.(), 20) < 20
    end

    test "an adb that never answers is killed when the time is up" do
      started = System.monotonic_time(:millisecond)
      assert {:timeout, :killed} = Adaptive.run_with_timeout("/bin/sleep", ["30"], 200)
      assert System.monotonic_time(:millisecond) - started < 5_000
    end

    test "one that keeps writing is killed when the time is up too" do
      started = System.monotonic_time(:millisecond)
      assert {:timeout, :killed} = Adaptive.run_with_timeout("/usr/bin/yes", [], 200)
      assert System.monotonic_time(:millisecond) - started < 5_000
    end

    test "the kill command per host" do
      assert Adaptive.kill_command({:unix, :darwin}, "42") == {"kill", ["-9", "42"]}

      assert Adaptive.kill_command({:win32, :nt}, "42") ==
               {"taskkill", ["/F", "/T", "/PID", "42"]}
    end

    test "an answer within the time is returned with its status" do
      assert {"hi\n", 0} = Adaptive.run_with_timeout("/bin/echo", ["hi"], 5_000)
      assert {_, 1} = Adaptive.run_with_timeout("/bin/sh", ["-c", "exit 1"], 5_000)
    end

    test "a tool that runs out of time is an error, not a crash" do
      assert {:error, message} = Adaptive.run_tool("/bin/sleep", ["30"], 200)
      assert message == "sleep 30 did not answer within 200 ms"
    end

    test "a tool's exit status and output reach the error" do
      assert {:ok, "hi\n"} = Adaptive.run_tool("/bin/echo", ["hi"], 5_000)

      assert {:error, "sh -c echo broken; exit 3 exited 3: broken"} =
               Adaptive.run_tool("/bin/sh", ["-c", "echo broken; exit 3"], 5_000)
    end
  end

  describe "fold/2" do
    test "waits for the posture and for display 0 to change screen" do
      opened = raw("api36_pixel_fold_opened.txt")
      committed_not_moved = String.replace(opened, "name='OPENED'", "name='CLOSED'")

      {opts, calls} =
        device([
          opened,
          committed_not_moved,
          committed_not_moved,
          raw("api36_pixel_fold_closed.txt")
        ])

      assert {:ok, %Adaptive{posture: :closed, display_size: {1080, 2092}}} =
               Adaptive.fold(@serial, opts)

      assert commands(calls.()) == [~w(emu fold)]
      assert [_, _, _, _, _] = calls.()
    end

    test "unfold waits for OPENED and the inner screen" do
      closed = raw("api36_pixel_fold_closed.txt")
      committed_not_moved = String.replace(closed, "name='CLOSED'", "name='OPENED'")
      {opts, calls} = device([closed, committed_not_moved, raw("api36_pixel_fold_opened.txt")])

      assert {:ok, %Adaptive{posture: :opened, display_size: {2208, 1840}}} =
               Adaptive.unfold(@serial, opts)

      assert commands(calls.()) == [~w(emu unfold)]
      assert [_, _, _, _] = calls.()
    end

    test "half-open sends posture 2 and waits for HALF_OPENED" do
      opened = raw("api36_pixel_fold_opened.txt")
      half = String.replace(opened, "name='OPENED'", "name='HALF_OPENED'")
      {opts, calls} = device([opened, opened, half])

      assert {:ok, %Adaptive{posture: :half_opened}} = Adaptive.half_open(@serial, opts)
      assert commands(calls.()) == [~w(emu posture 2)]
      assert [_, _, _, _] = calls.()
    end

    test "a KO from the emulator console is an error" do
      {opts, _} =
        device([raw("api36_pixel_fold_opened.txt")], fn _ ->
          {:ok, "KO: Posture 9 not supported\r\n"}
        end)

      assert {:error, "emulator console refused: Posture 9 not supported"} =
               Adaptive.fold(@serial, opts)
    end

    test "a device without fold states is refused before anything is sent" do
      {opts, calls} = device([raw("api36_foldable_1_1.txt")])
      assert {:error, "the device has no fold states" <> _} = Adaptive.fold(@serial, opts)
      assert commands(calls.()) == []
    end

    test "a phone is refused without touching it" do
      {opts, calls} = device([raw("api36_pixel_fold_opened.txt")])
      assert {:error, _} = Adaptive.fold("R5CW3089HVB", opts)
      assert calls.() == []
    end
  end

  describe "split/3 and unsplit/3" do
    test "starts the partner, moves the app's task to the side stage, waits for the bounds" do
      script = fn
        ["shell", "cmd", "package", "resolve-activity" | _] ->
          {:ok,
           "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\ncom.android.settings/.Settings\n"}

        _ ->
          {:ok, ""}
      end

      {opts, calls} =
        device([raw("api36_pixel_fold_opened.txt"), raw("api36_pixel_fold_split.txt")], script)

      assert {:ok, state} = Adaptive.split(@serial, @clock_pkg, opts)
      assert Adaptive.split?(state, @clock_pkg)

      %{id: task} =
        Adaptive.app_task(
          Adaptive.parse_state(raw("api36_pixel_fold_opened.txt")) |> elem(1),
          @clock_pkg
        )

      assert [_resolve, ~w(shell am start -W -n com.android.settings/.Settings), move] =
               commands(calls.())

      assert move == Adaptive.wm_shell(["splitscreen", "moveToSideStage", "#{task}", "1"])
    end

    test "the app on the other side, or beside another app, is not done" do
      script = fn
        ["shell", "cmd", "package", "resolve-activity" | rest] ->
          {:ok, "priority=0\n#{List.last(rest)}/.Main\n"}

        _ ->
          {:ok, ""}
      end

      {opts, _} =
        device([raw("api36_pixel_fold_opened.txt"), raw("api36_pixel_fold_split.txt")], script)

      assert {:error, _} = Adaptive.split(@serial, @clock_pkg, [position: :left] ++ opts)

      {opts, _} =
        device([raw("api36_pixel_fold_opened.txt"), raw("api36_pixel_fold_split.txt")], script)

      assert {:error, _} =
               Adaptive.split(@serial, @clock_pkg, [with: "com.android.chrome"] ++ opts)
    end

    test "unsplit waits until the task covers the display" do
      {opts, calls} =
        device([
          raw("api36_pixel_fold_split.txt"),
          raw("api36_pixel_fold_split.txt"),
          raw("api36_pixel_fold_opened.txt")
        ])

      assert {:ok, state} = Adaptive.unsplit(@serial, @clock_pkg, opts)
      refute Adaptive.split?(state, @clock_pkg)

      assert [
               [
                 "shell",
                 "dumpsys",
                 "activity",
                 "service",
                 "SystemUIService",
                 "WMShell",
                 "splitscreen",
                 "exitSplitScreen",
                 _
               ]
             ] = commands(calls.())
    end
  end

  describe "resize/3" do
    test "a resize that never shows puts the previous size back" do
      {opts, calls} = device([raw("api36_pixel_fold_opened.txt")])
      assert {:error, message} = Adaptive.resize(@serial, {1600, 1840}, opts)
      assert message =~ "display size 1600x1840 did not take effect"
      assert message =~ "put the previous display size back"
      assert commands(calls.()) == [~w(shell wm size 1600x1840), ~w(shell wm size reset)]
      # the rollback ran inside the same 2000 ms
      assert opts[:clock].() <= 2_000
    end

    test "when putting it back fails too, the error names the command" do
      script = fn
        ~w(shell wm size reset) -> {:error, "adb: device offline"}
        _ -> {:ok, ""}
      end

      {opts, _} = device([raw("api36_pixel_fold_opened.txt")], script)
      assert {:error, message} = Adaptive.resize(@serial, {1600, 1840}, opts)
      assert message =~ "run `adb -s emulator-5554 shell wm size reset`"
    end

    test "a resize that shows is left in place" do
      resized =
        raw("api36_pixel_fold_opened.txt")
        |> String.replace(
          "Physical size: 2208x1840\n",
          "Physical size: 2208x1840\nOverride size: 1600x1840\n"
        )
        |> String.replace(" cur=2208x1840", " cur=1600x1840")
        |> String.replace("sw701dp w841dp h701dp", "sw610dp w610dp h701dp")
        |> String.replace("[0,0][2208,1840]", "[0,0][1600,1840]")

      {opts, calls} = device([raw("api36_pixel_fold_opened.txt"), resized], fn _ -> {:ok, ""} end)

      assert {:ok, %Adaptive{override_size: {1600, 1840}}} =
               Adaptive.resize(@serial, {1600, 1840}, opts)

      assert commands(calls.()) == [~w(shell wm size 1600x1840)]
    end
  end

  describe "reset_size/2" do
    test "waits until the override is gone and the display is back" do
      resized =
        raw("api36_pixel_fold_opened.txt")
        |> String.replace(
          "Physical size: 2208x1840\n",
          "Physical size: 2208x1840\nOverride size: 1600x1840\n"
        )
        |> String.replace(" cur=2208x1840", " cur=1600x1840")
        |> String.replace("sw701dp w841dp h701dp", "sw610dp w610dp h701dp")
        |> String.replace("[0,0][2208,1840]", "[0,0][1600,1840]")

      {opts, calls} = device([resized, resized, raw("api36_pixel_fold_opened.txt")])

      assert {:ok, %Adaptive{override_size: nil, display_size: {2208, 1840}}} =
               Adaptive.reset_size(@serial, opts)

      assert commands(calls.()) == [~w(shell wm size reset)]
      assert [_, _, _, _] = calls.()
    end

    test "names the command when the override stays" do
      resized =
        String.replace(
          raw("api36_pixel_fold_opened.txt"),
          "Physical size: 2208x1840\n",
          "Physical size: 2208x1840\nOverride size: 1600x1840\n"
        )

      {opts, _} = device([resized])
      assert {:error, message} = Adaptive.reset_size(@serial, opts)
      assert message =~ "run `adb -s emulator-5554 shell wm size reset`"
    end
  end

  describe "attach_keyboard/2 and detach_keyboard/2" do
    @listed "Devices:\n  14: Mob USB Keyboard\n    Classes: KEYBOARD | ALPHAKEY | EXTERNAL\n"

    test "registers the keyboard, waits until it is listed, and unplugs it" do
      {:ok, inputs} = Agent.start_link(fn -> ["Devices:\n", @listed, @listed, "Devices:\n"] end)
      test = self()

      script = fn ["shell", "dumpsys", "input"] ->
        {:ok, Agent.get_and_update(inputs, fn [h | t] -> {h, if(t == [], do: [h], else: t)} end)}
      end

      {opts, _} = device([raw("api36_pixel_fold_opened.txt")], script)

      spawn = fn argv ->
        send(test, {:spawned, argv})
        {:ok, %{send: &send(test, {:sent, &1}), close: fn -> send(test, :closed) end}}
      end

      assert {:ok, keyboard} = Adaptive.attach_keyboard(@serial, [spawn: spawn] ++ opts)
      assert_received {:spawned, ["-s", @serial, "shell", "uinput", "-"]}
      assert_received {:sent, json}
      assert json == Adaptive.keyboard_register_json() <> "\n"
      refute_received :closed

      assert :ok = Adaptive.detach_keyboard(keyboard, opts)
      assert_received :closed
      # listed twice more after the close, then gone: the detach waited.
      assert Agent.get(inputs, & &1) == ["Devices:\n"]
    end

    test "a keyboard that stays listed after the close is an error" do
      {opts, _} = device([raw("api36_pixel_fold_opened.txt")], fn _ -> {:ok, @listed} end)
      keyboard = %{serial: @serial, stream: %{close: fn -> :ok end}}

      assert {:error, "keyboard detached did not take effect" <> _} =
               Adaptive.detach_keyboard(keyboard, opts)
    end

    test "a keyboard that never shows up is unplugged and reported" do
      {opts, _} = device([raw("api36_pixel_fold_opened.txt")], fn _ -> {:ok, "Devices:\n"} end)
      test = self()
      spawn = fn _ -> {:ok, %{send: fn _ -> :ok end, close: fn -> send(test, :closed) end}} end

      assert {:error, "keyboard attached did not take effect" <> _} =
               Adaptive.attach_keyboard(@serial, [spawn: spawn] ++ opts)

      assert_received :closed
    end
  end

  defp flush do
    receive do
      msg -> [msg | flush()]
    after
      0 -> []
    end
  end
end
