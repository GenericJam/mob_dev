defmodule MobDev.AdaptiveTest do
  use ExUnit.Case, async: true

  alias MobDev.Adaptive

  # Each fixture is the real output of `adb shell <Adaptive.state_script()>`
  # on an emulator 36.5.10 AVD (API 35 / API 36 google_apis arm64 images).
  @fixtures Path.expand("../fixtures/adaptive", __DIR__)

  defp fixture(name) do
    {:ok, state} = Adaptive.parse_state(File.read!(Path.join(@fixtures, name)))
    state
  end

  @clock "com.google.android.deskclock"

  describe "parse_state/1" do
    test "Pixel Fold unfolded: inner display, landscape" do
      state = fixture("api36_pixel_fold_opened.txt")

      assert state.posture == :opened
      assert state.rotation == 0
      assert state.display_size == {2208, 1840}
      assert state.physical_size == {2208, 1840}
      assert state.override_size == nil
      assert state.density == 420
      assert state.screen_dp == %{sw: 701, w: 841, h: 701}
      assert state.orientation == :landscape
    end

    test "Pixel Fold folded: the default display is the outer screen" do
      state = fixture("api36_pixel_fold_closed.txt")

      assert state.posture == :closed
      assert state.display_size == {1080, 2092}
      assert state.screen_dp == %{sw: 411, w: 411, h: 797}
      assert state.orientation == :portrait
    end

    test "reads display 0 even when another display is listed first" do
      # The generic foldable_1_1 profile on API 36 boots its outer screen as
      # a separate display, which `dumpsys window displays` prints before
      # display 0 (1053x1872, sw432dp).
      state = fixture("api36_foldable_1_1.txt")

      assert state.posture == :default
      assert state.display_size == {2106, 2106}
      assert state.screen_dp.sw == 864
      assert state.density == 390
    end

    test "API 35 Pixel 9 Pro Fold" do
      state = fixture("api35_pixel_9_pro_fold_opened.txt")

      assert state.posture == :opened
      assert state.display_size == {2076, 2152}
      assert state.screen_dp == %{sw: 852, w: 852, h: 883}
      assert state.orientation == :portrait
    end

    test "tasks carry their package, display, bounds and visibility" do
      state = fixture("api36_pixel_fold_split.txt")

      assert %{id: 8, display: 0, bounds: {1117, 0, 2208, 1840}, visible: true} =
               Adaptive.app_task(state, @clock)

      assert %{id: 9, bounds: {0, 0, 1091, 1840}, visible: true} =
               Adaptive.app_task(state, "com.android.settings")
    end

    test "API 37 (emulator 37.3.10) reads the same, split screen included" do
      state = fixture("api37_pixel_fold_opened.txt")

      assert %{posture: :opened, display_size: {2208, 1840}, density: 420, user_rotation: :free} =
               state

      assert state.screen_dp == %{sw: 701, w: 841, h: 701}
      refute Adaptive.split?(state, "com.google.android.deskclock")

      assert Adaptive.split?(
               fixture("api37_pixel_fold_split.txt"),
               "com.google.android.deskclock"
             )
    end

    test "reads whether the rotation is locked" do
      assert fixture("api36_pixel_fold_opened.txt").user_rotation == :free
      assert fixture("api36_pixel_fold_rotated_locked.txt").user_rotation == {:lock, 90}
    end
  end

  describe "split?/2" do
    test "true when the app's visible task is narrower than the display" do
      assert Adaptive.split?(fixture("api36_pixel_fold_split.txt"), @clock)
    end

    test "false for the same app full screen, and for an app with no task" do
      refute Adaptive.split?(fixture("api36_pixel_fold_opened.txt"), @clock)
      refute Adaptive.split?(fixture("api36_pixel_fold_split.txt"), "com.example.none")
    end
  end

  describe "posture_settled?/3" do
    setup do
      %{
        opened: fixture("api36_pixel_fold_opened.txt"),
        closed: fixture("api36_pixel_fold_closed.txt")
      }
    end

    test "a fold is done once the posture and the display have both changed", ctx do
      assert Adaptive.posture_settled?(ctx.closed, ctx.opened, :closed)
    end

    test "a committed posture on the old screen is not done yet", ctx do
      # The device-state service commits CLOSED before display 0 moves to
      # the outer screen.
      lagging = %{ctx.opened | posture: :closed}
      refute Adaptive.posture_settled?(lagging, ctx.opened, :closed)
    end

    test "half-open stays on the inner screen, so no size change is needed", ctx do
      half = %{ctx.opened | posture: :half_opened}
      assert Adaptive.posture_settled?(half, ctx.opened, :half_opened)
    end

    test "the wrong posture is never done", ctx do
      refute Adaptive.posture_settled?(ctx.opened, ctx.closed, :closed)
    end
  end

  describe "config_current?/1 and tasks_within_display?/1" do
    test "real states are current" do
      for name <- File.ls!(@fixtures), String.ends_with?(name, ".txt") do
        state = fixture(name)
        assert Adaptive.config_current?(state), name
        assert Adaptive.tasks_within_display?(state), name
      end
    end

    test "a display resized before its configuration followed is not current" do
      # Seen on emulator-5594: `cur=1600x1840` while the config still said
      # w841dp h701dp.
      state = %{fixture("api36_pixel_fold_opened.txt") | display_size: {1600, 1840}}
      refute Adaptive.config_current?(state)
    end

    test "a visible task reaching past the display still has its old bounds" do
      state = %{fixture("api36_pixel_fold_split.txt") | display_size: {1600, 1840}}
      refute Adaptive.tasks_within_display?(state)
    end
  end

  describe "size_settled?/2" do
    test "an override is settled once the display has the size, in either orientation" do
      state = %{fixture("api36_pixel_fold_opened.txt") | override_size: {1600, 1840}}
      refute Adaptive.size_settled?(state, {1600, 1840})
      assert Adaptive.size_settled?(%{state | display_size: {1600, 1840}}, {1600, 1840})
      assert Adaptive.size_settled?(%{state | display_size: {1840, 1600}}, {1600, 1840})
    end

    test "a reset is settled once the override is gone and the display is physical size" do
      state = fixture("api36_pixel_fold_opened.txt")
      assert Adaptive.size_settled?(state, nil)
      refute Adaptive.size_settled?(%{state | override_size: {1600, 1840}}, nil)
      refute Adaptive.size_settled?(%{state | display_size: {1600, 1840}}, nil)
    end
  end

  describe "parse_emu_reply/1" do
    test "OK is success" do
      assert Adaptive.parse_emu_reply("OK\r\n") == :ok
    end

    test "KO is an error even though adb exits 0" do
      assert {:error, "emulator console refused: Posture 9 not supported"} =
               Adaptive.parse_emu_reply("KO: Posture 9 not supported\r\n")
    end
  end

  describe "command builders" do
    test "postures map to emulator console commands" do
      assert Adaptive.posture_command(:closed) == ["emu", "fold"]
      assert Adaptive.posture_command(:opened) == ["emu", "unfold"]
      assert Adaptive.posture_command(:half_opened) == ["emu", "posture", "2"]
    end

    test "rotation locks to a quarter-turn index, or frees the sensor" do
      assert Adaptive.rotate_command(270) == {:ok, ["shell", "wm", "user-rotation", "lock", "3"]}
      assert Adaptive.rotate_command(0) == {:ok, ["shell", "wm", "user-rotation", "lock", "0"]}
      assert Adaptive.rotate_command(:auto) == {:ok, ["shell", "wm", "user-rotation", "free"]}
      assert {:error, _} = Adaptive.rotate_command(45)
    end

    test "split positions are the WM Shell's SplitPosition values" do
      assert Adaptive.split_position(:left) == {:ok, "0"}
      assert Adaptive.split_position(:right) == {:ok, "1"}
      assert {:error, _} = Adaptive.split_position(:top)
    end

    test "WM Shell commands go through SystemUI's dumpsys" do
      assert Adaptive.wm_shell(["splitscreen", "exitSplitScreen", "8"]) ==
               ~w(shell dumpsys activity service SystemUIService WMShell splitscreen exitSplitScreen 8)
    end
  end

  describe "recovery_hint/2" do
    test "quotes a wireless-debugging serial for the shell (GenericJam/mob_dev#209)" do
      serial = "adb-R5CW3089HVB-AbCdEf (2)._adb-tls-connect._tcp"

      assert Adaptive.recovery_hint(serial, nil) =~ "`adb -s '#{serial}' shell wm size reset`"

      assert Adaptive.recovery_hint(serial, {1080, 2400}) =~
               "`adb -s '#{serial}' shell wm size 1080x2400`"

      assert Adaptive.recovery_hint("emulator-5554", nil) =~
               "`adb -s emulator-5554 shell wm size reset`"
    end
  end

  describe "parse_resolved_activity/1" do
    test "picks the component line" do
      output =
        "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\n" <>
          "com.android.settings/.Settings\n"

      assert Adaptive.parse_resolved_activity(output) == "com.android.settings/.Settings"
    end

    test "nil when nothing resolves" do
      assert Adaptive.parse_resolved_activity("No activity found\n") == nil
    end
  end

  describe "parse_size_spec/2" do
    setup do: %{state: fixture("api36_pixel_fold_opened.txt")}

    test "WIDTHxHEIGHT is pixels", %{state: state} do
      assert Adaptive.parse_size_spec("1200x1800", state) == {:ok, {1200, 1800}}
    end

    test "a bare width keeps the physical height", %{state: state} do
      assert Adaptive.parse_size_spec("1200", state) == {:ok, {1200, 1840}}
    end

    test "dp converts at the display density", %{state: state} do
      # 600dp at 420dpi = 1575px: the sw600dp breakpoint.
      assert Adaptive.parse_size_spec("600dp", state) == {:ok, {1575, 1840}}
    end

    test "rejects junk and zero", %{state: state} do
      assert {:error, _} = Adaptive.parse_size_spec("wide", state)
      assert {:error, _} = Adaptive.parse_size_spec("0x1800", state)
    end
  end

  describe "describe/1" do
    test "names posture, rotation, size, override and dp" do
      state = %{fixture("api36_pixel_fold_opened.txt") | override_size: {1600, 1840}}

      assert Adaptive.describe(state) ==
               "posture opened, rotation 0, display 2208x1840 (override 1600x1840), " <>
                 "sw701dp 841x701dp, landscape"
    end
  end

  describe "keyboard_listed?/1" do
    # `dumpsys input` on API 36 with the uinput keyboard registered.
    @listed """
    Input Manager State:
      Devices:
        14: Mob USB Keyboard
          Classes: KEYBOARD | ALPHAKEY | EXTERNAL
          Path: /dev/input/event13
          Enabled: true
    """

    test "an external alphabetic keyboard by that name is attached" do
      assert Adaptive.keyboard_listed?(@listed)
    end

    test "absent, or present without the EXTERNAL keyboard classes, is not attached" do
      refute Adaptive.keyboard_listed?(String.replace(@listed, "Mob USB Keyboard", "Other"))

      refute Adaptive.keyboard_listed?(
               String.replace(@listed, "KEYBOARD | ALPHAKEY | EXTERNAL", "CURSOR")
             )
    end

    test "the register command is one JSON line uinput accepts" do
      json = Adaptive.keyboard_register_json()
      refute json =~ "\n"

      assert %{
               "command" => "register",
               "name" => "Mob USB Keyboard",
               "configuration" => [ev, keys]
             } =
               :json.decode(json)

      assert ev == %{"type" => "UI_SET_EVBIT", "data" => [1]}
      assert keys["data"] == Enum.to_list(1..127)
    end
  end
end
