defmodule Mix.Tasks.Mob.DoctorTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Mob.Doctor

  describe "__elixir_check_result__/2 (MOB-596)" do
    test "the pinned device runtime is OTP 29, whose first supporting Elixir matches mix.exs" do
      device_otp = MobDev.OtpDownloader.otp_major()
      assert device_otp == 29

      min = Doctor.__min_elixir__(device_otp)
      assert min == "1.20.0"
      assert Version.match?(min, Mix.Project.config()[:elixir])
      refute Version.match?("1.19.5", Mix.Project.config()[:elixir])
    end

    test "fails Elixir 1.19.x: it does not support the device runtime's OTP 29" do
      assert {:fail, "Elixir", detail, fix} = Doctor.__elixir_check_result__("1.19.5", 29)

      assert detail =~ "1.19.5"
      assert detail =~ "OTP 29"
      assert detail =~ "1.20.0"
      assert fix =~ "mise use elixir@1.20 erlang@29"
    end

    test "fails Elixir 1.18.x" do
      assert {:fail, "Elixir", detail, _fix} = Doctor.__elixir_check_result__("1.18.4", 29)
      assert detail =~ "1.18.4"
    end

    test "accepts Elixir 1.20.0 and later, release candidates of later minors included" do
      for vsn <- ["1.20.0", "1.20.5", "1.21.0-rc.0"] do
        assert {:ok, "Elixir", ^vsn, nil} = Doctor.__elixir_check_result__(vsn, 29)
      end
    end

    test "a device OTP major with no known supporting Elixir raises instead of passing" do
      assert_raise KeyError, fn -> Doctor.__elixir_check_result__("1.20.5", 30) end
    end
  end

  describe "__otp_check_result__/2" do
    test "fails OTP 26: Elixir 1.20 needs OTP 27" do
      assert {:fail, "OTP", detail, fix} = Doctor.__otp_check_result__("26", 29)
      assert detail =~ "OTP 27 or later required"
      assert fix =~ "erlang@29"
    end

    test "warns OTP 27 and 28: older than the device runtime's OTP 29" do
      for otp <- ["27", "28"] do
        assert {:warn, "OTP", detail, _fix} = Doctor.__otp_check_result__(otp, 29)
        assert detail =~ "OTP 29 recommended"
      end
    end

    test "accepts the device runtime's OTP" do
      assert {:ok, "OTP", "29 " <> _erts, nil} = Doctor.__otp_check_result__("29", 29)
    end
  end

  describe "__zig_install_fix__/0" do
    test "pins the exact application-build Zig version" do
      fix = Mix.Tasks.Mob.Doctor.__zig_install_fix__()

      assert fix =~ MobDev.Toolchain.required_zig_version()
      refute fix =~ "zig 0.15"
      refute fix =~ "ziglang.org/download"
    end
  end

  describe "__zig_check_result__/1" do
    test "accepts only the exact version" do
      version = MobDev.Toolchain.required_zig_version()

      assert {:ok, "zig", ^version, nil} =
               Mix.Tasks.Mob.Doctor.__zig_check_result__({:ok, version})
    end

    test "fails an installed 0.15.x version" do
      assert {:fail, "zig", detail, fix} =
               Mix.Tasks.Mob.Doctor.__zig_check_result__({:version_mismatch, "0.15.2"})

      assert detail =~ "0.15.2"
      assert fix =~ MobDev.Toolchain.required_zig_version()
    end

    test "fails another nightly" do
      assert {:fail, "zig", detail, _fix} =
               Mix.Tasks.Mob.Doctor.__zig_check_result__(
                 {:version_mismatch, "0.17.0-dev.270+different"}
               )

      assert detail =~ "0.17.0-dev.270+different"
    end

    test "fails when `zig version` fails" do
      assert {:fail, "zig", detail, _fix} =
               Mix.Tasks.Mob.Doctor.__zig_check_result__(
                 {:version_command_failed, "dyld failure", 127}
               )

      assert detail =~ "exited 127"
      assert detail =~ "dyld failure"
    end
  end

  describe "__inactive_nif_plugins_check__/2 (MOB-281)" do
    test "no row when every NIF plugin is activated" do
      assert Mix.Tasks.Mob.Doctor.__inactive_nif_plugins_check__([], [:mob_scanner]) == []
    end

    test "warns, naming the plugin and the config line to set" do
      assert [{:warn, "plugin activation", detail, fix}] =
               Mix.Tasks.Mob.Doctor.__inactive_nif_plugins_check__([:mob_scanner], [:mob_camera])

      assert detail =~ "not activated, though they ship NIFs: mob_scanner"
      assert fix =~ "config :mob, :plugins, [:mob_camera, :mob_scanner]"
    end
  end

  # MOB-609
  describe "__exqlite_build_check__/2 (pre-MOB-609 Android build.zig)" do
    @required ~s|const exqlite_src = required(b, "exqlite_src", "Absolute path to deps/exqlite/c_src");|
    @optional ~s|const exqlite_src = b.option([]const u8, "exqlite_src", "...") orelse "";|

    test "no exqlite and a build.zig that requires the flag: a warning with the update" do
      assert [{:warn, "exqlite option" <> _, problem, fix}] =
               Mix.Tasks.Mob.Doctor.__exqlite_build_check__(nil, @required)

      assert problem =~ "Android build fails"
      assert fix =~ "Update build.zig and CMakeLists.txt"
    end

    test "an updated build.zig, or an app with exqlite, is fine" do
      assert Mix.Tasks.Mob.Doctor.__exqlite_build_check__(nil, @optional) == []

      assert Mix.Tasks.Mob.Doctor.__exqlite_build_check__("/app/deps/exqlite/c_src", @required) ==
               []
    end
  end

  describe "__missing_plugin_options__/2 (pre-plugin build.zig detection)" do
    # The real declaration shape every template uses.
    @declared """
    const plugin_c_nifs = b.option([]const u8, "plugin_c_nifs", "...") orelse "";
    const plugin_zig_nifs = b.option([]const u8, "plugin_zig_nifs", "...") orelse "";
    const plugin_jni_sources = b.option([]const u8, "plugin_jni_sources", "...") orelse "";
    """

    test "a plugin-aware build file is missing nothing" do
      assert Mix.Tasks.Mob.Doctor.__missing_plugin_options__(
               @declared,
               ~w(plugin_c_nifs plugin_zig_nifs plugin_jni_sources)
             ) == []
    end

    test "a pre-plugin build file is missing every option" do
      pre_plugin = """
      const driver_tab = b.option([]const u8, "driver_tab", "...") orelse "";
      """

      assert Mix.Tasks.Mob.Doctor.__missing_plugin_options__(
               pre_plugin,
               ~w(plugin_c_nifs plugin_zig_nifs plugin_jni_sources)
             ) == ~w(plugin_c_nifs plugin_zig_nifs plugin_jni_sources)
    end

    test "a partially upgraded build file reports only the absent options" do
      partial = """
      const plugin_c_nifs = b.option([]const u8, "plugin_c_nifs", "...") orelse "";
      """

      assert Mix.Tasks.Mob.Doctor.__missing_plugin_options__(
               partial,
               ~w(plugin_c_nifs plugin_zig_nifs plugin_jni_sources)
             ) == ~w(plugin_zig_nifs plugin_jni_sources)
    end

    test "an unquoted mention (a comment) does not count as declared" do
      comment_only = "// TODO: add plugin_c_nifs support"

      assert Mix.Tasks.Mob.Doctor.__missing_plugin_options__(comment_only, ["plugin_c_nifs"]) ==
               ["plugin_c_nifs"]
    end
  end

  describe "__ios_swift_glob_status__/1" do
    @tracked """
    b.dependOnDirectoryContents(.{ .cwd_relative = b.fmt("{s}/ios", .{mob_dir}) });
    var mob_ios = std.Io.Dir.openDirAbsolute(glob_io, b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true }) catch @panic("mob ios dir not found");
    """

    defp status(content), do: Mix.Tasks.Mob.Doctor.__ios_swift_glob_status__(content)

    test "the 0.17-dev glob that calls b.build_root fails" do
      assert status("""
             var mob_ios = b.build_root.handle.openDir(glob_io, b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true }) catch @panic("mob ios dir not found");
             """) == :build_root
    end

    test "the 0.17.0 glob passes only when it declares the directory a configure dependency" do
      assert status(@tracked) == :ok

      assert status("""
             var mob_ios = std.Io.Dir.openDirAbsolute(glob_io, b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true }) catch @panic("mob ios dir not found");
             """) == :untracked

      assert status("""
             // b.dependOnDirectoryContents(.{ .cwd_relative = mob_ios_dir });
             var mob_ios = std.Io.Dir.openDirAbsolute(glob_io, mob_ios_dir, .{ .iterate = true }) catch @panic("x");
             """) == :untracked

      assert status("""
             b.dependOnDirectoryContents(.{ .cwd_relative = "some/other/directory" });
             var mob_ios = std.Io.Dir.openDirAbsolute(glob_io, b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true }) catch @panic("x");
             """) == :untracked
    end

    test "a migration comment that names the old field passes" do
      assert status("// Replaced b.build_root.handle.openDir with openDirAbsolute.\n" <> @tracked) ==
               :ok
    end

    test "a use after a string holding //, and one split across lines, fail" do
      assert status("""
             const url = "https://example"; _ = b.build_root;
             """) == :build_root

      assert status("""
             var dir = b
                 .build_root.handle;
             """) == :build_root
    end

    test "the name inside a string or a multiline string passes" do
      assert status("""
             const note = "b.build_root was removed";
             const text =
                 \\\\see b.build_root
             ;
             """) == :ok
    end
  end

  describe "__component_event_jni_mismatched__/1 (MOB-98 JNI owner check)" do
    test "flags the pre-fix declaration (bare external fun, no @JvmStatic)" do
      pre_fix = """
      object MobNativeViewRegistry {
          external fun nativeDeliverComponentEvent(handle: Int, event: String, payloadJson: String)
      }
      """

      assert Mix.Tasks.Mob.Doctor.__component_event_jni_mismatched__(pre_fix)
    end

    test "does not flag the corrected declaration (@JvmStatic, owned by MobBridge)" do
      fixed = """
      object MobBridge {
          @JvmStatic external fun nativeDeliverComponentEvent(handle: Int, event: String, payloadJson: String)
      }
      """

      refute Mix.Tasks.Mob.Doctor.__component_event_jni_mismatched__(fixed)
    end

    test "does not flag a file that doesn't declare the callback at all" do
      refute Mix.Tasks.Mob.Doctor.__component_event_jni_mismatched__("object MobBridge {}")
    end

    test "does not flag @JvmStatic on its own line above external fun (idiomatic Kotlin)" do
      # mix mob.doctor only warns — it never re-checks a hand-applied fix, so
      # a false positive here would tell a dev "still broken" forever even
      # after they correctly ported it in the idiomatic two-line style.
      fixed = """
      object MobBridge {
          @JvmStatic
          external fun nativeDeliverComponentEvent(handle: Int, event: String, payloadJson: String)
      }
      """

      refute Mix.Tasks.Mob.Doctor.__component_event_jni_mismatched__(fixed)
    end
  end

  describe "__sheet_dismiss_wire_shape_stale__/1 (MOB-104 dismissal wire shape)" do
    test "flags a sheet renderer that still dismisses through nativeSendTap" do
      pre_fix = """
      object MobBridge {
          @JvmStatic external fun nativeSendTap(handle: Int)
      }

      @Composable
      private fun MobSheet(node: MobNode) {
          fun sendDismissOnce() {
              dismissHandle?.let { MobBridge.nativeSendTap(it) }
          }
      }
      """

      assert Mix.Tasks.Mob.Doctor.__sheet_dismiss_wire_shape_stale__(pre_fix)
    end

    test "does not flag once nativeSendDismiss has been ported in" do
      fixed = """
      object MobBridge {
          @JvmStatic external fun nativeSendTap(handle: Int)
          @JvmStatic external fun nativeSendDismiss(handle: Int)
      }

      @Composable
      private fun MobSheet(node: MobNode) {
          fun sendDismissOnce() {
              dismissHandle?.let { MobBridge.nativeSendDismiss(it) }
          }
      }
      """

      refute Mix.Tasks.Mob.Doctor.__sheet_dismiss_wire_shape_stale__(fixed)
    end

    test "does not flag @JvmStatic split across lines (idiomatic Kotlin)" do
      # Same trap the MOB-98 kernel fell into: doctor only warns and never
      # re-checks, so a false positive tells a dev "still broken" forever.
      fixed = """
      object MobBridge {
          @JvmStatic
          external fun nativeSendDismiss(handle: Int)
      }

      private fun MobSheet(node: MobNode) {}
      """

      refute Mix.Tasks.Mob.Doctor.__sheet_dismiss_wire_shape_stale__(fixed)
    end

    test "does not flag an app generated before Mob.UI.sheet/2 existed" do
      # No MobSheet means no sheet support to be wrong about — warning here
      # would be pure noise on every pre-0.4.24 project.
      no_sheets = """
      object MobBridge {
          @JvmStatic external fun nativeSendTap(handle: Int)
      }
      """

      refute Mix.Tasks.Mob.Doctor.__sheet_dismiss_wire_shape_stale__(no_sheets)
    end

    test "tolerates whitespace variation in the MobSheet signature" do
      pre_fix = """
      object MobBridge { @JvmStatic external fun nativeSendTap(handle: Int) }
      private fun MobSheet (node: MobNode) {}
      """

      assert Mix.Tasks.Mob.Doctor.__sheet_dismiss_wire_shape_stale__(pre_fix)
    end
  end

  describe "__startup_status_hooks_missing__/1 (Android boot status)" do
    test "reports both methods for a MobBridge that predates them" do
      pre_fix = """
      object MobBridge {
          @JvmStatic
          fun setTheme(json: String) {}
      }
      """

      assert Mix.Tasks.Mob.Doctor.__startup_status_hooks_missing__(pre_fix) ==
               ["setStartupPhase", "setStartupError"]
    end

    test "reports only the one still missing from a partial port" do
      partial = """
      object MobBridge {
          @JvmStatic fun setStartupPhase(phase: String) {}
      }
      """

      assert Mix.Tasks.Mob.Doctor.__startup_status_hooks_missing__(partial) == ["setStartupError"]
    end

    test "reports nothing once both are ported, @JvmStatic on its own line" do
      fixed = """
      object MobBridge {
          @JvmStatic
          fun setStartupPhase(phase: String) {}

          @JvmStatic
          public fun setStartupError(error: String) {}
      }
      """

      assert Mix.Tasks.Mob.Doctor.__startup_status_hooks_missing__(fixed) == []
    end

    test "reports a port missing @JvmStatic, which GetStaticMethodID can't find" do
      instance_only = """
      object MobBridge {
          fun setStartupPhase(phase: String) {}
          @JvmStatic fun  setStartupError (error: String) {}
      }
      """

      assert Mix.Tasks.Mob.Doctor.__startup_status_hooks_missing__(instance_only) ==
               ["setStartupPhase"]
    end
  end

  describe "__gpu_view_on_surface_view__/1 (MOB-559 gpu_view surface)" do
    test "flags a gpu_view rendered through a GLSurfaceView" do
      pre_fix = """
      @Composable
      private fun MobGpuView(node: MobNode, modifier: Modifier) {
          AndroidView(factory = { ctx -> MobGpuSurfaceView(ctx) { _ -> } })
      }

      private class MobGpuSurfaceView(
          context: android.content.Context,
          onCompileError: (String?) -> Unit = {}
      ) : GLSurfaceView(context) {
      }
      """

      assert Mix.Tasks.Mob.Doctor.__gpu_view_on_surface_view__(pre_fix)
    end

    test "does not flag the TextureView port, whose comments still name GLSurfaceView" do
      # The fixed template explains why it isn't a GLSurfaceView. A kernel
      # matching the bare word would report the port as broken forever.
      fixed = """
      // (see MobGpuTextureView for why not a GLSurfaceView).
      @Composable
      private fun MobGpuView(node: MobNode, modifier: Modifier) {
          AndroidView(factory = { ctx -> MobGpuTextureView(ctx) { _ -> } })
      }

      // GpuView draws into a TextureView, not a GLSurfaceView (MOB-559).
      private class MobGpuTextureView(
          context: android.content.Context,
          private val onCompileError: (String?) -> Unit = {}
      ) : TextureView(context), TextureView.SurfaceTextureListener {
      }
      """

      refute Mix.Tasks.Mob.Doctor.__gpu_view_on_surface_view__(fixed)
    end

    test "does not flag an app's own GLSurfaceView next to a ported gpu_view" do
      no_gpu_view = """
      private fun MobGpuView(node: MobNode, modifier: Modifier) {}
      private class SomeOtherGl(context: Context) : GLSurfaceView(context)
      """

      refute Mix.Tasks.Mob.Doctor.__gpu_view_on_surface_view__(no_gpu_view)
    end
  end

  describe "__android_device_results__/2 (GenericJam/mob_dev#209)" do
    @mdns "adb-R5CW3089HVB-AbCdEf (2)._adb-tls-connect._tcp"

    @devices """
    List of devices attached
    emulator-5554\tdevice
    R5CW3089HVB\tunauthorized
    #{@mdns}\tdevice
    192.168.1.5:5555\toffline

    """

    @devices_long """
    List of devices attached
    emulator-5554          device product:sdk_gphone64_x86_64 model:sdk_gphone64_x86_64 device:emu64xa transport_id:1
    R5CW3089HVB            unauthorized usb:1-1 transport_id:2
    #{@mdns} device product:r0sxx model:SM_S901B device:r0s transport_id:3
    192.168.1.5:5555       offline transport_id:4

    """

    test "lists each authorized device by model and whole serial" do
      assert [{:ok, "Android devices", names, nil} | _] =
               Mix.Tasks.Mob.Doctor.__android_device_results__(@devices, @devices_long)

      assert names == "sdk gphone64 x86 64 (emulator-5554), SM S901B (#{@mdns})"
    end

    test "warns about an unauthorized and an offline device, by whole serial" do
      assert [
               {:ok, "Android devices", _, nil},
               {:warn, "Android device R5CW3089HVB",
                "unauthorized — USB debugging prompt not accepted", _},
               {:warn, "Android device 192.168.1.5:5555",
                "offline — adb can see the device but cannot communicate", _}
             ] = Mix.Tasks.Mob.Doctor.__android_device_results__(@devices, @devices_long)
    end

    test "an unauthorized wireless-debugging device keeps its whole serial" do
      devices = "List of devices attached\n#{@mdns}\tunauthorized\n"

      assert [
               {:warn, "Android devices", "none authorized", _},
               {:warn, "Android device " <> @mdns, "unauthorized" <> _, _}
             ] = Mix.Tasks.Mob.Doctor.__android_device_results__(devices, "")
    end

    test "a device without a model in adb devices -l is named by its serial" do
      devices = "List of devices attached\nadb-R5CW3089HVB-AbCdEf\tdevice\n"

      # Only the `(2)` device, whose serial starts with this one, has a model.
      assert [{:ok, "Android devices", "adb-R5CW3089HVB-AbCdEf (adb-R5CW3089HVB-AbCdEf)", nil}] =
               Mix.Tasks.Mob.Doctor.__android_device_results__(devices, @devices_long)
    end

    test "no device is a warning" do
      assert [{:warn, "Android devices", "none authorized", _}] =
               Mix.Tasks.Mob.Doctor.__android_device_results__(
                 "List of devices attached\n\n",
                 ""
               )
    end
  end

  describe "__otp_dir_check__/2 (MOB-553)" do
    @tag :tmp_dir
    test "an OTP cache not extracted from the pinned tarball warns", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "otp-android-d199a49a")
      File.mkdir_p!(Path.join(dir, "erts-17.1.1/lib"))
      File.write!(Path.join(dir, "erts-17.1.1/lib/crypto.a"), "")
      File.write!(Path.join(dir, "erts-17.1.1/lib/libcrypto.a"), "")

      assert {:warn, "OTP Android", detail, _fix} =
               Mix.Tasks.Mob.Doctor.__otp_dir_check__("Android", dir)

      assert detail =~ "pinned tarball"

      {:ok, pin} =
        MobDev.Download.pin(MobDev.OtpDownloader.download_url("otp-android-d199a49a"))

      MobDev.Download.mark_verified(dir, pin)

      assert {:ok, "OTP Android", "otp-android-d199a49a (erts-17.1.1)", nil} =
               Mix.Tasks.Mob.Doctor.__otp_dir_check__("Android", dir)
    end
  end

  describe "__kotlin_gradle_plugin_rows__/1 (MOB-497 CVE-2026-53914)" do
    @tag :tmp_dir
    test "warns, naming the file and version, for a pre-migration mob_new app", %{
      tmp_dir: root
    } do
      write!(root, "android/build.gradle", """
      buildscript {
          dependencies {
              classpath 'com.android.tools.build:gradle:8.2.0'
              classpath 'org.jetbrains.kotlin:kotlin-gradle-plugin:1.9.22'
          }
      }
      """)

      assert [{:warn, "Kotlin Gradle plugin (android/build.gradle)", problem, _fix}] =
               Mix.Tasks.Mob.Doctor.__kotlin_gradle_plugin_rows__(root)

      assert problem =~ "1.9.22"
      assert problem =~ "CVE-2026-53914"
    end

    @tag :tmp_dir
    test "is silent for the migrated template", %{tmp_dir: root} do
      write!(root, "android/build.gradle", """
      buildscript {
          dependencies {
              classpath 'com.android.tools.build:gradle:9.3.3'
              classpath 'org.jetbrains.kotlin:kotlin-gradle-plugin:2.4.21'
              classpath 'org.jetbrains.kotlin:compose-compiler-gradle-plugin:2.4.21'
          }
      }
      """)

      assert Mix.Tasks.Mob.Doctor.__kotlin_gradle_plugin_rows__(root) == []
    end

    @tag :tmp_dir
    test "warns when AGP 9's built-in Kotlin is left on its own KGP", %{tmp_dir: root} do
      write!(root, "android/build.gradle", """
      buildscript { dependencies { classpath 'com.android.tools.build:gradle:9.3.3' } }
      """)

      assert [{:warn, "Kotlin Gradle plugin (android/build.gradle)", problem, _fix}] =
               Mix.Tasks.Mob.Doctor.__kotlin_gradle_plugin_rows__(root)

      assert problem =~ "2.2.10"
    end

    @tag :tmp_dir
    test "is silent when there is no Android project", %{tmp_dir: root} do
      assert Mix.Tasks.Mob.Doctor.__kotlin_gradle_plugin_rows__(root) == []
    end
  end

  describe "__target_sdk_rows__/2 (MOB-619)" do
    @tag :tmp_dir
    test "warns an app on the old template's targetSdk 35, naming Play's floor", %{
      tmp_dir: root
    } do
      write!(
        root,
        "android/app/build.gradle",
        "android {\n    compileSdk 35\n    targetSdk 35\n}\n"
      )

      assert [{:warn, "Android targetSdk (android/app/build.gradle)", problem, fix}] =
               Mix.Tasks.Mob.Doctor.__target_sdk_rows__(root, ~D[2026-12-30])

      assert problem =~ "targetSdk 35"
      assert problem =~ "API 36 since 2026-08-31"
      assert fix =~ "MOB-619"
    end

    @tag :tmp_dir
    test "passes the current template, and is silent without an Android app", %{tmp_dir: root} do
      assert Mix.Tasks.Mob.Doctor.__target_sdk_rows__(root, ~D[2026-12-30]) == []

      write!(root, "android/app/build.gradle", "        targetSdk 37\n")

      assert [{:ok, "Android targetSdk (android/app/build.gradle)", "targetSdk 37", nil}] =
               Mix.Tasks.Mob.Doctor.__target_sdk_rows__(root, ~D[2026-12-30])
    end
  end

  defp write!(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end
end
