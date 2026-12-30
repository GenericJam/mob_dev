defmodule MobDev.NativeBuildTest do
  # async: false — a handful of tests in this module mutate process-global
  # env vars (`MOB_CACHE_DIR`, `MOB_MLX_LOCAL_TARBALL_DIR`) inside the
  # maybe_bundle_mlx_metallib/1 describe block. Running async with
  # MobDev.OtpDownloaderTest (which reads MOB_CACHE_DIR via OtpDownloader.
  # cache_dir/1) races and surfaces the polluted path as a real assertion
  # failure. Whole module is sync; 82 tests in ~200ms — the parallelism
  # gain isn't worth the env-var-shared-state hazard.
  use ExUnit.Case, async: false

  alias MobDev.NativeBuild

  describe "__apply_slim_env__/1 (MOB-73 --slim gate)" do
    setup do
      # Save/restore MOB_SLIM across the test since it's process-global.
      previous = System.get_env("MOB_SLIM")

      on_exit(fn ->
        case previous do
          nil -> System.delete_env("MOB_SLIM")
          val -> System.put_env("MOB_SLIM", val)
        end
      end)

      :ok
    end

    test "true publishes MOB_SLIM=1 so the slim gate actually fires" do
      # Before MOB-73 this went through `Process.put(:mob_slim, true)` and
      # `maybe_slim_otp_bundle/2` never consulted the dict — so `mix mob.deploy
      # --slim` was a silent no-op. The env-var read at native_build.ex:5861
      # is what the strip pass gates on; the helper's job is to set it. Revert
      # to Process.put and this fails.
      System.put_env("MOB_SLIM", "0")
      :ok = NativeBuild.__apply_slim_env__(true)
      assert System.get_env("MOB_SLIM") == "1"
    end

    test "false publishes MOB_SLIM=0 so --no-slim is explicit and observable" do
      System.put_env("MOB_SLIM", "1")
      :ok = NativeBuild.__apply_slim_env__(false)
      assert System.get_env("MOB_SLIM") == "0"
    end
  end

  describe "build_zig_supports_abi?/2" do
    test "true when the build.zig declares the ABI as a quoted string literal" do
      src = ~s|
        if (std.mem.eql(u8, abi, "arm64-v8a")) return "aarch64-linux-android";
        if (std.mem.eql(u8, abi, "x86_64")) return "x86_64-linux-android";
      |

      assert NativeBuild.build_zig_supports_abi?(src, "arm64-v8a")
      assert NativeBuild.build_zig_supports_abi?(src, "x86_64")
    end

    test "false when the ABI is absent (e.g. a pre-x86_64 mob_new < 0.4.5 build.zig)" do
      src = ~s|
        if (std.mem.eql(u8, abi, "arm64-v8a")) return "aarch64-linux-android";
        if (std.mem.eql(u8, abi, "armeabi-v7a")) return "arm-linux-androideabi";
        // ERROR: unsupported -Dabi (expected arm64-v8a or armeabi-v7a)
      |

      assert NativeBuild.build_zig_supports_abi?(src, "armeabi-v7a")
      refute NativeBuild.build_zig_supports_abi?(src, "x86_64")
    end
  end

  describe "inject_page_size_flag/1" do
    test "injects the 16 KB flag into a stale build.zig's -shared link" do
      src = ~s|    const run = b.addSystemCommand(&.{ ndk_clang, target_arg, "-shared" });|
      assert {:patched, out} = NativeBuild.inject_page_size_flag(src)
      assert out =~ ~s|"-shared", "-Wl,-z,max-page-size=16384" })|
      assert out =~ "max-page-size=16384"
    end

    test "patches every -shared link (app .so + sqlite .so)" do
      src = ~s|
        const run = b.addSystemCommand(&.{ ndk_clang, target_arg, "-shared" });
        const run = b.addSystemCommand(&.{ ndk_clang, target_arg, "-shared" });
      |

      assert {:patched, out} = NativeBuild.inject_page_size_flag(src)
      assert [_, _, _] = String.split(out, "max-page-size=16384")
    end

    test "idempotent — already-aligned build.zig is left unchanged" do
      # mirrors how the mob_new template / a hand-fixed app (e.g. Io) carries it
      src = ~s|
        const run = b.addSystemCommand(&.{ ndk_clang, target_arg, "-shared" });
        run.addArg("-Wl,-z,max-page-size=16384");
      |

      assert {:already, ^src} = NativeBuild.inject_page_size_flag(src)
    end

    test "no_match when the -shared link line is unrecognized" do
      src = ~s|    // a build.zig that does its linking some other way|
      assert {:no_match, ^src} = NativeBuild.inject_page_size_flag(src)
    end
  end

  describe "__driver_tab_formats__/1 + regen_driver_tab!/0" do
    test "detects the formats whose generated files exist" do
      zig_paths = Mix.Tasks.Mob.RegenDriverTab.target_paths(:zig)
      c_paths = Mix.Tasks.Mob.RegenDriverTab.target_paths(:c)

      assert NativeBuild.__driver_tab_formats__(fn _ -> false end) == []
      assert NativeBuild.__driver_tab_formats__(&(&1 == zig_paths.android)) == [:zig]
      assert NativeBuild.__driver_tab_formats__(&(&1 == c_paths.ios)) == [:c]
      assert NativeBuild.__driver_tab_formats__(fn _ -> true end) == [:zig, :c]
    end

    test "rewrites a stale on-disk driver_tab (the :nif_not_loaded footgun)" do
      dir =
        Path.join(System.tmp_dir!(), "mob_driver_tab_regen_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(dir, "priv/generated"))
      stale_path = Path.join(dir, "priv/generated/driver_tab_android.zig")
      File.write!(stale_path, "// stale — generated before a plugin was added\n")

      cwd = File.cwd!()
      File.cd!(dir)

      try do
        assert :ok = NativeBuild.regen_driver_tab!()
        regenerated = File.read!(stale_path)
        refute regenerated =~ "stale"
        # The zig sibling is regenerated alongside; the c format stays absent.
        assert File.exists?(Path.join(dir, "priv/generated/driver_tab_ios.zig"))
        refute File.exists?(Path.join(dir, "priv/generated/driver_tab_ios.c"))
      after
        File.cd!(cwd)
        File.rm_rf!(dir)
      end
    end

    test "leaves a project with no generated driver_tab untouched" do
      dir =
        Path.join(System.tmp_dir!(), "mob_driver_tab_none_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      cwd = File.cwd!()
      File.cd!(dir)

      try do
        assert :ok = NativeBuild.regen_driver_tab!()
        assert File.ls!(dir) == []
      after
        File.cd!(cwd)
        File.rm_rf!(dir)
      end
    end

    # MOB-394: a blank app with `mix mob.enable tflite` had no generated table,
    # so it linked against mob's core Android table, which has no TFLite entry:
    # NxTfliteMob loaded as :nif_not_loaded on the device.
    test "creates a table with the TFLite entry for a host with nx_tflite_mob" do
      host = regen_host([{:nx_tflite_mob, "nx_tflite_mob"}])

      for table <- ["driver_tab_android.zig", "driver_tab_ios.zig"] do
        assert File.read!(Path.join(host, "priv/generated/#{table}")) =~
                 "extern fn tflite_nif_nif_init()"
      end
    end

    test "creates a table with the NxEigen entry for a host with nx_eigen" do
      host = regen_host([{:nx_eigen, "nx_eigen"}])

      for table <- ["driver_tab_android.zig", "driver_tab_ios.zig"] do
        assert File.read!(Path.join(host, "priv/generated/#{table}")) =~
                 "extern fn nx_eigen_nif_init()"
      end
    end

    # EMLX is iOS-only and mob's core iOS table already registers it.
    test "creates no table for a host whose only built-in NIF is in the core table" do
      host = regen_host([{:emlx, "emlx"}])

      refute File.exists?(Path.join(host, "priv/generated"))
    end

    # A host Mix project (path deps on stub packages) with regen_driver_tab!/0
    # run inside it. Returns the host dir; the scratch root goes on test exit.
    defp regen_host(deps) do
      suffix = System.unique_integer([:positive])
      root = Path.join(System.tmp_dir!(), "mob_driver_tab_host_#{suffix}")
      on_exit(fn -> File.rm_rf!(root) end)
      host = Path.join(root, "host")
      File.mkdir_p!(host)

      dep_specs =
        for {app, dir} <- deps do
          dep_dir = Path.join(root, dir)
          File.mkdir_p!(dep_dir)

          File.write!(Path.join(dep_dir, "mix.exs"), """
          defmodule Stub#{suffix}#{Macro.camelize(dir)}.MixProject do
            use Mix.Project
            def project, do: [app: #{inspect(app)}, version: "0.1.0"]
          end
          """)

          "{#{inspect(app)}, path: #{inspect(dep_dir)}}"
        end

      File.write!(Path.join(host, "mix.exs"), """
      defmodule Host#{suffix}.MixProject do
        use Mix.Project
        def project, do: [app: :host, version: "0.1.0", deps: [#{Enum.join(dep_specs, ", ")}]]
      end
      """)

      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(:"host#{suffix}", host, fn _ ->
          assert :ok = NativeBuild.regen_driver_tab!()
        end)
      end)

      host
    end
  end

  describe "__merge_android_manifest_components__/2" do
    @manifest """
    <manifest xmlns:android="http://schemas.android.com/apk/res/android">
        <application android:label="X">
            <activity android:name=".MainActivity"/>
        </application>
    </manifest>
    """

    test "splices a component in just before </application>" do
      out =
        NativeBuild.__merge_android_manifest_components__(@manifest, [
          ~s(<service android:name="io.mob.nfc.MobNfcApduService" android:exported="true"/>)
        ])

      assert out =~ ~s(<service android:name="io.mob.nfc.MobNfcApduService")
      # inserted inside <application> (before its close, after the activity)
      assert out =~ ~r/MainActivity.*MobNfcApduService.*<\/application>/s
    end

    test "is idempotent on the component's android:name" do
      snippet = ~s(<service android:name="io.mob.nfc.MobNfcApduService"/>)
      once = NativeBuild.__merge_android_manifest_components__(@manifest, [snippet])
      twice = NativeBuild.__merge_android_manifest_components__(once, [snippet])
      assert once == twice
      assert [_, _] = String.split(once, "MobNfcApduService")
    end

    test "removing the plugin (empty set) strips the previously-injected region" do
      snippet = ~s(<service android:name="io.mob.nfc.MobNfcApduService"/>)
      with_svc = NativeBuild.__merge_android_manifest_components__(@manifest, [snippet])
      assert with_svc =~ "MobNfcApduService"
      # plugin removed → next build contributes no components → region gone
      cleaned = NativeBuild.__merge_android_manifest_components__(with_svc, [])
      refute cleaned =~ "MobNfcApduService"
      refute cleaned =~ "mob:plugin-components"
      assert cleaned == @manifest
    end

    test "swapping which plugin is active replaces the component (old one gone)" do
      a =
        NativeBuild.__merge_android_manifest_components__(@manifest, [
          ~s(<service android:name="io.a.Svc"/>)
        ])

      b =
        NativeBuild.__merge_android_manifest_components__(a, [
          ~s(<service android:name="io.b.Svc"/>)
        ])

      assert b =~ "io.b.Svc"
      refute b =~ "io.a.Svc"
    end

    test "no snippets → manifest unchanged" do
      assert NativeBuild.__merge_android_manifest_components__(@manifest, []) == @manifest
    end

    test "no </application> → returns manifest untouched rather than corrupting it" do
      weird = "<manifest></manifest>"
      assert NativeBuild.__merge_android_manifest_components__(weird, ["<service/>"]) == weird
    end

    test "preserves nested indentation, shifted into <application>" do
      snippet = "<service android:name=\"io.x.S\">\n  <intent-filter/>\n</service>"
      out = NativeBuild.__merge_android_manifest_components__(@manifest, [snippet])
      assert out =~ "        <service android:name=\"io.x.S\">"
      assert out =~ "          <intent-filter/>"
    end
  end

  describe "__res_target__/2 (plugin res path containment)" do
    @root "android/app/src/main"

    test "a normal res destination resolves to a copy target under res/" do
      assert {:ok, "android/app/src/main/res/xml/svc.xml"} =
               NativeBuild.__res_target__(@root, "res/xml/svc.xml")
    end

    test "a .. traversal that escapes res/ is rejected" do
      assert {:error, :escapes_res_dir} =
               NativeBuild.__res_target__(@root, "res/../../../build.gradle")
    end

    test "a deeper traversal to an arbitrary host path is rejected" do
      assert {:error, :escapes_res_dir} =
               NativeBuild.__res_target__(@root, "res/../../../../../../etc/hosts")
    end

    test "the res dir itself is allowed but a sibling of res/ is not" do
      assert {:ok, _} = NativeBuild.__res_target__(@root, "res")
      assert {:error, :escapes_res_dir} = NativeBuild.__res_target__(@root, "res/../resx/x")
    end
  end

  describe "__notify_hub_kotlin__/0" do
    test "generated hub is the stable io.mob.plugin seam with the three members" do
      src = NativeBuild.__notify_hub_kotlin__()
      assert src =~ "package io.mob.plugin"
      assert src =~ "object MobNotifyHub"
      assert src =~ ~s(const val CHANNEL_ID = "mob_notifications")
      assert src =~ "var notifyPid: Long = 0"
      assert src =~ "var pendingToken: String? = null"
    end
  end

  describe "__host_requirements_warning__/1" do
    test "no obligations → no warning" do
      assert NativeBuild.__host_requirements_warning__([]) == nil
    end

    test "renders one line per obligation, tagged with the plugin" do
      msg =
        NativeBuild.__host_requirements_warning__([
          %{plugin: :mob_screencast, requirement: "add the mediaProjection <service>"},
          %{plugin: :mob_camera, requirement: "declare a FileProvider"}
        ])

      assert msg =~ "manual steps the build can NOT do for you"
      assert msg =~ "[mob_screencast] add the mediaProjection <service>"
      assert msg =~ "[mob_camera] declare a FileProvider"
    end
  end

  describe "__elixir_lib_decision__/3 (which Elixir stdlib to bundle)" do
    test "missing configured path → detect from running BEAM" do
      assert NativeBuild.__elixir_lib_decision__(false, nil, "1.20.0") ==
               {:use_detected, :missing}
    end

    test "matching version → honor the configured path" do
      assert NativeBuild.__elixir_lib_decision__(true, "1.20.0", "1.20.0") ==
               {:use_configured}
    end

    test "version skew → fall back to the toolchain's stdlib" do
      # The exact bug this guards: mob.exs pinned 1.20.0-rc.5 while the toolchain
      # is 1.20.0 final. rc.5's elixir_quote lacks validate_quote/1, so bundling
      # it crashes on-device Ecto-migration compilation.
      assert NativeBuild.__elixir_lib_decision__(true, "1.20.0-rc.5", "1.20.0") ==
               {:use_detected, :version_skew}
    end

    test "present but unreadable version → honor config (can't prove it wrong)" do
      assert NativeBuild.__elixir_lib_decision__(true, nil, "1.20.0") ==
               {:use_configured}
    end
  end

  describe "__elixir_lib_skew_warning__/4" do
    test "names both versions, the failure mode, and the fallback" do
      msg =
        NativeBuild.__elixir_lib_skew_warning__(
          "/x/1.20.0-rc.5-otp-29/lib",
          "1.20.0-rc.5",
          "1.20.0",
          "/y/1.20.0-otp-29/lib"
        )

      assert msg =~ "1.20.0-rc.5"
      assert msg =~ "1.20.0"
      assert msg =~ "validate_quote/1"
      assert msg =~ "/y/1.20.0-otp-29/lib"
      assert msg =~ "mob.exs"
    end
  end

  describe "otp_dir_for_abi/3" do
    test "armeabi-v7a returns the arm32 path" do
      assert NativeBuild.otp_dir_for_abi("armeabi-v7a", "/otp/arm64", "/otp/arm32") ==
               "/otp/arm32"
    end

    test "arm64-v8a returns the arm64 path" do
      assert NativeBuild.otp_dir_for_abi("arm64-v8a", "/otp/arm64", "/otp/arm32") ==
               "/otp/arm64"
    end

    test "unknown ABI falls back to arm64" do
      assert NativeBuild.otp_dir_for_abi("x86_64", "/otp/arm64", "/otp/arm32") ==
               "/otp/arm64"
    end

    test "empty ABI string falls back to arm64" do
      assert NativeBuild.otp_dir_for_abi("", "/otp/arm64", "/otp/arm32") == "/otp/arm64"
    end

    test "x86_64 returns the x86_64 path when provided" do
      assert NativeBuild.otp_dir_for_abi("x86_64", "/otp/arm64", "/otp/arm32", "/otp/x86_64") ==
               "/otp/x86_64"
    end

    test "unknown ABI still falls back to arm64 when x86_64 path is provided" do
      assert NativeBuild.otp_dir_for_abi("x86", "/otp/arm64", "/otp/arm32", "/otp/x86_64") ==
               "/otp/arm64"
    end
  end

  describe "filter_serials/2" do
    @serials [
      "ZY22K6BSJM",
      "10.0.0.17:5555",
      "10.0.0.82:5555",
      "emulator-5554",
      "emulator-5556"
    ]

    test "nil returns all serials unchanged" do
      assert NativeBuild.filter_serials(@serials, nil) == @serials
    end

    test "an empty frozen target list selects nothing" do
      assert NativeBuild.filter_serials(@serials, []) == []
    end

    test "a frozen target list cannot grow when another adb device appears" do
      assert NativeBuild.filter_serials(@serials ++ ["UNRELATED"], ["emulator-5554"]) == [
               "emulator-5554"
             ]
    end

    test "a selected device disappearing fails instead of widening the target set" do
      assert {:error, message} =
               NativeBuild.resolve_frozen_adb_targets(
                 ["emulator-5554", "UNRELATED"],
                 ["emulator-5554", "PHONE"]
               )

      assert message =~ "PHONE"
      refute message =~ "UNRELATED"
    end

    test "exact serial match" do
      assert NativeBuild.filter_serials(@serials, "ZY22K6BSJM") == ["ZY22K6BSJM"]
    end

    test "matches wifi-adb serial when given bare IP" do
      assert NativeBuild.filter_serials(@serials, "10.0.0.17") == ["10.0.0.17:5555"]
    end

    test "matches wifi-adb serial when given full IP:port" do
      assert NativeBuild.filter_serials(@serials, "10.0.0.17:5555") == ["10.0.0.17:5555"]
    end

    test "matches emulator serial" do
      assert NativeBuild.filter_serials(@serials, "emulator-5554") == ["emulator-5554"]
    end

    test "non-matching id returns empty list" do
      assert NativeBuild.filter_serials(@serials, "NOPE") == []
    end
  end

  describe "__project_swift_sources_arg__/1" do
    test "joins extra iOS Swift sources as absolute comma-separated paths" do
      cwd = File.cwd!()

      assert NativeBuild.__project_swift_sources_arg__(
               project_swift_sources: ["ios/Bridge.swift", "../shared/Peer.swift"]
             ) ==
               Enum.join(
                 [
                   Path.expand("ios/Bridge.swift", cwd),
                   Path.expand("../shared/Peer.swift", cwd)
                 ],
                 ","
               )
    end

    test "defaults to an empty option value" do
      assert NativeBuild.__project_swift_sources_arg__([]) == ""
      assert NativeBuild.__project_swift_sources_arg__(project_swift_sources: nil) == ""
    end

    test "rejects comma-containing source entries" do
      assert_raise Mix.Error, ~r/must not contain commas/, fn ->
        NativeBuild.__project_swift_sources_arg__(project_swift_sources: ["a.swift,b.swift"])
      end
    end
  end

  describe "plugin Kotlin bootstrap helpers" do
    test "__parse_kotlin_package__ extracts the FQ package" do
      assert NativeBuild.__parse_kotlin_package__(
               "package io.mob.bluetooth\n\nobject MobBluetoothBridge {}"
             ) == "io.mob.bluetooth"
    end

    test "__parse_kotlin_package__ tolerates leading whitespace / comments before it" do
      src = "// header\n  package io.mob.bluetooth\n"
      assert NativeBuild.__parse_kotlin_package__(src) == "io.mob.bluetooth"
    end

    test "__parse_kotlin_package__ returns nil when there's no package line" do
      assert NativeBuild.__parse_kotlin_package__("object Foo {}") == nil
    end

    test "__bridge_kt_dest__ maps package + basename under the java root" do
      assert NativeBuild.__bridge_kt_dest__(
               "android/app/src/main/java",
               "io.mob.bluetooth",
               "MobBluetoothBridge.kt"
             ) == "android/app/src/main/java/io/mob/bluetooth/MobBluetoothBridge.kt"
    end

    test "__bootstrap_kotlin__ emits register() + activity handoff per bridge class" do
      src = NativeBuild.__bootstrap_kotlin__(["io.mob.bluetooth.MobBluetoothBridge"])
      assert src =~ "package io.mob.plugin"
      assert src =~ "import android.app.Activity"
      assert src =~ "object MobPluginBootstrap"
      assert src =~ "fun registerProcess()"
      assert src =~ "fun registerAll(activity: Activity)"
      assert src =~ "io.mob.bluetooth.MobBluetoothBridge.register()"
      assert src =~ "handOff(io.mob.bluetooth.MobBluetoothBridge, activity)"
      assert src =~ "collectPermissionProvider(io.mob.bluetooth.MobBluetoothBridge)"
      # The cast lives in the Any-typed helper, never inline against a final object.
      assert src =~ "private fun handOff(bridge: Any, activity: Activity)"
      assert src =~ "(bridge as? MobActivityAware)?.setActivity(activity)"
      assert src =~ "private fun collectPermissionProvider(bridge: Any)"
      assert src =~ "(bridge as? MobPermissionProvider)?.let {"
      refute src =~ "MobBluetoothBridge as? MobActivityAware"
    end

    # MOB-638: MobRuntime registers the bridges in a process that may never get
    # an activity, so register() can't sit behind the handOff; and an activity
    # from an older template calls registerAll alone, so it must still register.
    test "__bootstrap_kotlin__ registers once per process without an activity, and registerAll registers first" do
      src = NativeBuild.__bootstrap_kotlin__(["io.mob.wake.MobWakeBridge"])

      [_, process] = Regex.run(~r/fun registerProcess\(\) \{(.*?)\n    \}/s, src)
      [_, all] = Regex.run(~r/fun registerAll\(activity: Activity\) \{(.*?)\n    \}/s, src)

      assert process =~ "if (registered) return\n        registered = true"
      assert process =~ "io.mob.wake.MobWakeBridge.register()"
      assert process =~ "collectPermissionProvider(io.mob.wake.MobWakeBridge)"
      refute process =~ "activity"
      assert src =~ "@Synchronized\n    fun registerProcess()"

      assert all ==
               "\n        registerProcess()\n        handOff(io.mob.wake.MobWakeBridge, activity)"
    end

    test "__bootstrap_kotlin__ always exposes permissionsFor for core to consult" do
      # Present with bridges...
      with_bridge = NativeBuild.__bootstrap_kotlin__(["io.mob.location.MobLocationBridge"])

      assert with_bridge =~
               "private val permissionProviders = mutableListOf<MobPermissionProvider>()"

      assert with_bridge =~ "fun permissionsFor(cap: String): Array<String>?"

      # ...and without (so MobBridge can reference it unconditionally).
      empty = NativeBuild.__bootstrap_kotlin__([])
      assert empty =~ "fun permissionsFor(cap: String): Array<String>?"
      assert empty =~ "private val permissionProviders = mutableListOf<MobPermissionProvider>()"
    end

    test "__bootstrap_kotlin__ hands the activity to every bridge uniformly" do
      src =
        NativeBuild.__bootstrap_kotlin__([
          "io.mob.bluetooth.MobBluetoothBridge",
          "io.mob.zigextras.MobZigExtrasBridge"
        ])

      # One register() + one handOff() per class, no per-plugin branching, and
      # exactly one shared helper holding the single cast.
      assert [_, _] = Regex.scan(~r/\.register\(\)/, src)
      assert [_, _] = Regex.scan(~r/handOff\([\w.]+, activity\)/, src)
      assert [_, _] = Regex.scan(~r/collectPermissionProvider\([\w.]+\)/, src)
      assert [_] = Regex.scan(~r/as\? MobActivityAware/, src)
      assert [_] = Regex.scan(~r/as\? MobPermissionProvider/, src)
    end

    test "__bootstrap_kotlin__ emits empty bodies and no register helpers when no bridges" do
      src = NativeBuild.__bootstrap_kotlin__([])
      assert src =~ "fun registerProcess() {}"
      assert src =~ "fun registerAll(activity: Activity) {}"
      refute src =~ ".register()"
      refute src =~ "handOff"
      refute src =~ "collectPermissionProvider"
      refute src =~ "registered"
    end

    test "__bootstrap_kotlin__ splices the ui_components half into registerProcess" do
      ui = %{
        call: "registerUiComponents()",
        body:
          "\n\n    private fun registerUiComponents() {\n" <>
            "        com.example.app.MobNativeViewRegistry.register(\"Mob_Scene3d_Viewport\") { props, send ->\n" <>
            "            io.mob.scene3d.MobScene3dViewport(props, send)\n        }\n    }"
      }

      src = NativeBuild.__bootstrap_kotlin__(["io.mob.scene3d.MobScene3dBridge"], ui)

      # Auto-registered factories run first. A plugin bridge that owns the same
      # key therefore remains authoritative when register()/handOff() follows.
      assert src =~ "io.mob.scene3d.MobScene3dBridge.register()"
      assert src =~ "registerUiComponents()"

      register_pos = :binary.match(src, "MobScene3dBridge.register()") |> elem(0)
      ui_pos = :binary.match(src, "registerUiComponents()") |> elem(0)
      assert ui_pos < register_pos

      assert src =~ "private fun registerUiComponents()"
      assert src =~ ~s|com.example.app.MobNativeViewRegistry.register("Mob_Scene3d_Viewport")|
      assert src =~ "io.mob.scene3d.MobScene3dViewport(props, send)"
    end

    test "__bootstrap_kotlin__ registers ui_components even with zero bridge classes, without bridge helpers" do
      ui = %{
        call: "registerUiComponents()",
        body: "\n\n    private fun registerUiComponents() {\n    }"
      }

      src = NativeBuild.__bootstrap_kotlin__([], ui)

      assert src =~
               "fun registerProcess() {\n        if (registered) return\n        registered = true\n        registerUiComponents()\n    }"

      assert src =~ "fun registerAll(activity: Activity) {\n        registerProcess()\n    }"
      refute src =~ "handOff"
      refute src =~ "collectPermissionProvider(io"
    end

    test "__bootstrap_kotlin__ without a ui half matches the pre-ui output byte for byte" do
      assert NativeBuild.__bootstrap_kotlin__(["io.mob.x.Bridge"]) ==
               NativeBuild.__bootstrap_kotlin__(["io.mob.x.Bridge"], nil)

      refute NativeBuild.__bootstrap_kotlin__(["io.mob.x.Bridge"]) =~ "registerUiComponents"
    end

    test "__android_app_package__ finds the package of the file defining MobNativeViewRegistry" do
      root =
        Path.join(
          System.tmp_dir!(),
          "mob_app_pkg_#{System.unique_integer([:positive])}"
        )

      app_dir = Path.join(root, "com/genericjam/chopaat")
      plugin_dir = Path.join(root, "io/mob/plugin")
      File.mkdir_p!(app_dir)
      File.mkdir_p!(plugin_dir)

      on_exit(fn -> File.rm_rf!(root) end)

      # Decoy without the registry — must not win.
      File.write!(
        Path.join(plugin_dir, "MobPluginBootstrap.kt"),
        "package io.mob.plugin\n\nobject MobPluginBootstrap {}\n"
      )

      File.write!(
        Path.join(app_dir, "MobBridge.kt"),
        "package com.genericjam.chopaat\n\nobject MobNativeViewRegistry {}\n"
      )

      assert NativeBuild.__android_app_package__(root) == "com.genericjam.chopaat"
    end

    test "__android_app_package__ is nil when no file defines the registry" do
      root =
        Path.join(
          System.tmp_dir!(),
          "mob_app_pkg_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      assert NativeBuild.__android_app_package__(root) == nil
    end

    test "__runtime_kotlin__ loads and starts the app it is generated for" do
      src = NativeBuild.__runtime_kotlin__("wake_control")
      assert src =~ "package io.mob.plugin"
      assert src =~ "object MobRuntime"
      # The library mob_dev builds (lib<app>.so), and src/<app>.erl's module:
      # the BEAM runs <app>:start/0.
      assert src =~ ~s(private const val APP = "wake_control")
      assert src =~ "System.loadLibrary(APP)"
      assert src =~ "nativeRunBeam(APP)"
    end

    test "__runtime_kotlin__ matches mob's JNI entry points and runtime states" do
      src = NativeBuild.__runtime_kotlin__("my_app")

      # mob_beam.zig exports Java_io_mob_plugin_MobRuntime_<name>; a renamed or
      # retyped one is an UnsatisfiedLinkError on the device, not a build error.
      for decl <- [
            "@JvmStatic private external fun nativeInit(context: Context)",
            "@JvmStatic private external fun nativeAttachActivity(activity: Activity)",
            "@JvmStatic private external fun nativeClaimStart(): Boolean",
            "@JvmStatic private external fun nativeRunBeam(appModule: String)",
            "@JvmStatic private external fun nativeState(): Int"
          ] do
        assert src =~ decl
      end

      # runtime_state.zig: idle 0, starting 1, ready 2, failed 3.
      assert src =~ "private const val READY = 2"
      assert src =~ "private const val FAILED = 3"
    end

    test "__runtime_kotlin__ claims the start before it spawns the BEAM's thread" do
      src = NativeBuild.__runtime_kotlin__("my_app")

      [_, ensure] =
        Regex.run(
          ~r/fun ensureStarted\(context: Context, launchIntent: Intent\?\) \{(.*?)\n    \}/s,
          src
        )

      claim = :binary.match(ensure, "if (!nativeClaimStart()) return") |> elem(0)
      spawn = :binary.match(ensure, ~s|Thread({ boot(app) }, "beam-main").start()|) |> elem(0)
      assert claim < spawn

      # The bridges are registered before the BEAM can load a plugin NIF.
      [_, set_up] =
        Regex.run(~r/private fun setUp\(from: Context\): Context \{(.*?)\n    \}/s, src)

      assert set_up =~ "nativeInit(app)\n            MobPluginBootstrap.registerProcess()"
    end

    test "__activity_aware_kotlin__ emits the stable MobActivityAware contract" do
      src = NativeBuild.__activity_aware_kotlin__()
      assert src =~ "package io.mob.plugin"
      assert src =~ "import android.app.Activity"
      assert src =~ "interface MobActivityAware {"
      assert src =~ "fun setActivity(activity: Activity)"
    end

    test "__permission_provider_kotlin__ emits the stable MobPermissionProvider contract" do
      src = NativeBuild.__permission_provider_kotlin__()
      assert src =~ "package io.mob.plugin"
      assert src =~ "interface MobPermissionProvider {"
      assert src =~ "fun permissionsFor(cap: String): Array<String>?"
    end
  end

  describe "__merge_android_permissions__/2" do
    @manifest_with_perms """
    <?xml version="1.0" encoding="utf-8"?>
    <manifest xmlns:android="http://schemas.android.com/apk/res/android"
        package="com.example.app">
        <uses-permission android:name="android.permission.INTERNET" />
        <uses-permission android:name="android.permission.CAMERA" />
        <uses-permission android:name="android.permission.RECORD_AUDIO" />

        <application
            android:label="App">
        </application>
    </manifest>
    """

    @manifest_without_perms """
    <?xml version="1.0" encoding="utf-8"?>
    <manifest xmlns:android="http://schemas.android.com/apk/res/android"
        package="com.example.app">
        <application
            android:label="App">
        </application>
    </manifest>
    """

    test "is a no-op when permission list is empty" do
      assert NativeBuild.__merge_android_permissions__(@manifest_with_perms, []) ==
               @manifest_with_perms
    end

    test "removing the plugin strips its managed permission region, keeping host perms" do
      added =
        NativeBuild.__merge_android_permissions__(@manifest_with_perms, [
          "android.permission.BLUETOOTH_CONNECT"
        ])

      assert added =~ "BLUETOOTH_CONNECT"
      cleaned = NativeBuild.__merge_android_permissions__(added, [])
      refute cleaned =~ "BLUETOOTH_CONNECT"
      refute cleaned =~ "mob:plugin-permissions"
      # host-declared permissions are untouched
      assert cleaned =~ "android.permission.INTERNET"
      assert cleaned == @manifest_with_perms
    end

    test "a host-declared permission is not duplicated into the managed region" do
      out =
        NativeBuild.__merge_android_permissions__(@manifest_with_perms, [
          "android.permission.CAMERA"
        ])

      # CAMERA already declared by hand → not added again
      assert [_, _] = String.split(out, ~s(android:name="android.permission.CAMERA"))
    end

    test "forward-only: an existing UNFENCED entry is treated as host-authored" do
      # Simulates an app an older mob_dev already patched (CAMERA appended
      # unfenced). It's indistinguishable from a hand-added permission, so it is
      # neither re-added to the fence nor removed when the plugin goes away.
      with_plugin =
        NativeBuild.__merge_android_permissions__(@manifest_with_perms, [
          "android.permission.CAMERA"
        ])

      assert with_plugin == @manifest_with_perms
      refute with_plugin =~ "mob:plugin-permissions"

      # plugin removed → the pre-existing unfenced CAMERA line survives
      cleaned = NativeBuild.__merge_android_permissions__(with_plugin, [])
      assert cleaned =~ "android.permission.CAMERA"
    end

    test "is a no-op when every permission is already declared" do
      perms = ["android.permission.CAMERA", "android.permission.INTERNET"]

      assert NativeBuild.__merge_android_permissions__(@manifest_with_perms, perms) ==
               @manifest_with_perms
    end

    test "adds only missing permissions, dedup against existing" do
      # Project has INTERNET + CAMERA + RECORD_AUDIO (3 lines). Plugin set
      # contributes 4 of which 1 (CAMERA) is already there → expect 3 + 3 = 6
      # uses-permission tags in the result, no duplicates.
      perms = [
        "android.permission.CAMERA",
        "android.permission.BLUETOOTH_CONNECT",
        "android.permission.BLUETOOTH_SCAN",
        "android.permission.POST_NOTIFICATIONS"
      ]

      result = NativeBuild.__merge_android_permissions__(@manifest_with_perms, perms)

      tags = Regex.scan(~r/<uses-permission android:name="([^"]+)"/, result)
      names = Enum.map(tags, fn [_, name] -> name end)

      assert [_, _, _, _, _, _] = names
      assert Enum.uniq(names) == names

      assert "android.permission.BLUETOOTH_CONNECT" in names
      assert "android.permission.BLUETOOTH_SCAN" in names
      assert "android.permission.POST_NOTIFICATIONS" in names
    end

    test "the managed region sits after host permissions (before <application)" do
      perms = ["android.permission.BLUETOOTH_CONNECT"]
      result = NativeBuild.__merge_android_permissions__(@manifest_with_perms, perms)

      # Host perms stay first; the fenced plugin perm follows, still before
      # <application: INTERNET, CAMERA, RECORD_AUDIO, then BLUETOOTH_CONNECT.
      offsets =
        for tag <- [
              "android.permission.INTERNET",
              "android.permission.CAMERA",
              "android.permission.RECORD_AUDIO",
              "android.permission.BLUETOOTH_CONNECT"
            ],
            do: :binary.match(result, tag) |> elem(0)

      assert offsets == Enum.sort(offsets)
    end

    test "inserts before <application when manifest has no existing permissions" do
      perms = ["android.permission.CAMERA"]
      result = NativeBuild.__merge_android_permissions__(@manifest_without_perms, perms)

      assert String.contains?(
               result,
               ~s(<uses-permission android:name="android.permission.CAMERA" />)
             )

      perm_idx = :binary.match(result, "android.permission.CAMERA") |> elem(0)
      app_idx = :binary.match(result, "<application") |> elem(0)
      assert perm_idx < app_idx
    end

    test "is idempotent — running twice gives the same result" do
      perms = ["android.permission.BLUETOOTH_CONNECT", "android.permission.BLUETOOTH_SCAN"]
      once = NativeBuild.__merge_android_permissions__(@manifest_with_perms, perms)
      twice = NativeBuild.__merge_android_permissions__(once, perms)
      assert once == twice
    end
  end

  describe "__merge_gradle_deps__/2" do
    @gradle """
    plugins {
        id 'com.android.application'
    }

    android {
        namespace 'com.example.app'
    }

    dependencies {
        implementation 'androidx.appcompat:appcompat:1.6.1'
        implementation 'androidx.camera:camera-camera2:1.3.4'
    }
    """

    test "is a no-op when dep list is empty" do
      assert NativeBuild.__merge_gradle_deps__(@gradle, []) == @gradle
    end

    test "removing the plugin strips its managed dep region, keeping host deps" do
      added = NativeBuild.__merge_gradle_deps__(@gradle, ["com.example:foo:1.0.0"])
      assert added =~ "com.example:foo:1.0.0"
      # region lives inside the dependencies block
      assert added =~ ~r/dependencies\s*\{.*mob:plugin-deps.*\}/s
      cleaned = NativeBuild.__merge_gradle_deps__(added, [])
      refute cleaned =~ "com.example:foo:1.0.0"
      refute cleaned =~ "mob:plugin-deps"
      assert cleaned =~ "androidx.appcompat:appcompat:1.6.1"
      assert cleaned == @gradle
    end

    test "is a no-op when every dep is already present" do
      deps = ["androidx.appcompat:appcompat:1.6.1", "androidx.camera:camera-camera2:1.3.4"]
      assert NativeBuild.__merge_gradle_deps__(@gradle, deps) == @gradle
    end

    test "adds only missing deps inside the dependencies block" do
      deps = [
        "com.github.PhilJay:MPAndroidChart:v3.1.0",
        "androidx.appcompat:appcompat:1.6.1",
        "com.example:foo:1.0.0"
      ]

      result = NativeBuild.__merge_gradle_deps__(@gradle, deps)

      assert String.contains?(
               result,
               ~s(implementation "com.github.PhilJay:MPAndroidChart:v3.1.0")
             )

      assert String.contains?(result, ~s(implementation "com.example:foo:1.0.0"))

      # Existing appcompat dep stays its original form — no duplicate.
      appcompat_count =
        Regex.scan(~r/androidx\.appcompat:appcompat:1\.6\.1/, result) |> length()

      assert appcompat_count == 1
    end

    test "inserts inside the dependencies block (before its closing brace)" do
      deps = ["com.example:foo:1.0.0"]
      result = NativeBuild.__merge_gradle_deps__(@gradle, deps)

      # The new implementation line lives between `dependencies {` and the next
      # closing `}` — not floating at end-of-file.
      [{deps_open, _}] = Regex.run(~r/dependencies\s*\{/, result, return: :index)
      foo_idx = :binary.match(result, "com.example:foo:1.0.0") |> elem(0)
      # Find the closing brace of the dependencies block (first `}` after deps_open).
      close_idx =
        (binary_part(result, deps_open, byte_size(result) - deps_open)
         |> :binary.match("}")
         |> elem(0)) + deps_open

      assert deps_open < foo_idx
      assert foo_idx < close_idx
    end

    test "is idempotent — running twice gives the same result" do
      deps = ["com.github.PhilJay:MPAndroidChart:v3.1.0"]
      once = NativeBuild.__merge_gradle_deps__(@gradle, deps)
      twice = NativeBuild.__merge_gradle_deps__(once, deps)
      assert once == twice
    end

    test "falls back to appending a fresh dependencies block when none exists" do
      content = """
      plugins {
          id 'com.android.application'
      }
      """

      result =
        NativeBuild.__merge_gradle_deps__(content, ["com.example:foo:1.0.0"])

      assert String.contains?(result, "dependencies {")
      assert String.contains?(result, ~s(implementation "com.example:foo:1.0.0"))
    end
  end

  describe "check_ndk_sysroot/1 (MOB-72)" do
    test "names the missing sysroot path and the SDK resolution order" do
      missing =
        Path.join(System.tmp_dir!(), "no_such_sysroot_#{System.unique_integer([:positive])}")

      assert {:error, msg} = NativeBuild.check_ndk_sysroot(missing)
      assert msg =~ missing
      assert msg =~ "local.properties"
    end

    test "accepts an existing sysroot dir" do
      assert :ok = NativeBuild.check_ndk_sysroot(System.tmp_dir!())
    end
  end

  describe "read_sdk_dir/1" do
    setup do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "mob_native_build_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(tmp, "android"))
      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, project: tmp}
    end

    test "returns {:ok, dir} when sdk.dir is set", %{project: project} do
      File.write!(
        Path.join([project, "android", "local.properties"]),
        "sdk.dir=/opt/Android/sdk\n"
      )

      assert {:ok, "/opt/Android/sdk"} = NativeBuild.read_sdk_dir(project)
    end

    test "trims trailing whitespace and resolves ~", %{project: project} do
      home = System.user_home!()

      File.write!(
        Path.join([project, "android", "local.properties"]),
        "sdk.dir=~/Library/Android/sdk   \n"
      )

      assert {:ok, dir} = NativeBuild.read_sdk_dir(project)
      assert dir == Path.expand("~/Library/Android/sdk")
      assert String.starts_with?(dir, home)
    end

    test "returns :error when local.properties is missing", %{project: project} do
      assert :error = NativeBuild.read_sdk_dir(project)
    end

    test "returns :error when local.properties has no sdk.dir line", %{project: project} do
      File.write!(
        Path.join([project, "android", "local.properties"]),
        "# placeholder\nsome.other=value\n"
      )

      assert :error = NativeBuild.read_sdk_dir(project)
    end
  end

  describe "android_toolchain_available?/1" do
    setup do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "mob_native_build_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(tmp, "android"))

      sdk_dir = Path.join(tmp, "fake_sdk")
      File.mkdir_p!(sdk_dir)

      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, project: tmp, sdk_dir: sdk_dir}
    end

    test "false when local.properties is missing", %{project: project} do
      refute NativeBuild.android_toolchain_available?(project)
    end

    test "false when sdk.dir points at a missing directory", %{project: project} do
      File.write!(
        Path.join([project, "android", "local.properties"]),
        "sdk.dir=/nonexistent/path/to/sdk\n"
      )

      refute NativeBuild.android_toolchain_available?(project)
    end

    test "true requires adb on PATH plus an existing sdk.dir", %{
      project: project,
      sdk_dir: sdk_dir
    } do
      File.write!(
        Path.join([project, "android", "local.properties"]),
        "sdk.dir=#{sdk_dir}\n"
      )

      expected = System.find_executable("adb") != nil
      assert NativeBuild.android_toolchain_available?(project) == expected
    end
  end

  describe "ios_toolchain_available?/0" do
    test "matches the actual macOS + xcrun status of the host" do
      macos? = match?({:unix, :darwin}, :os.type())
      xcrun? = System.find_executable("xcrun") != nil
      assert NativeBuild.ios_toolchain_available?() == (macos? and xcrun?)
    end
  end

  # ── narrow_platforms_for_device/2 ─────────────────────────────────────────
  #
  # Regression-critical helper. The bug timeline this guards against:
  #
  # - 0.3.16/0.3.17: `ios_physical_udid?/1` matched by UDID format only, so
  #   sim UDIDs were classified physical → device build → installer crash.
  #
  # - 0.3.18: predicate fixed (uses Discovery.IOS.list_devices/0). But the
  #   narrowing in `build_all/1` was `not ios_physical_udid? -> drop iOS`.
  #   With the fix, sim UDIDs returned false → iOS got stripped → no
  #   sim build, silent "No native build targets found" message.
  #
  # - 0.3.19: replaced narrowing with `ios_device?/1` (matches sim or
  #   physical via discovery). Extracted to public `narrow_platforms_for_device/2`
  #   in 0.3.21 so the deployer can reuse the same call site.
  #
  # We test against values that don't appear in the local discovery so the
  # behaviour is reproducible regardless of which devices happen to be
  # connected when the tests run. The format-only fallback in
  # `ios_physical_udid?/1` covers the discovery-empty case for these.

  describe "narrow_platforms_for_device/2 and /3" do
    # Tests inject an empty discovery list so the format-only fallback
    # paths (ios_physical_udid?/1) are exercised without the LAN EPMD
    # scan in IOS.list_devices/0 — that scan can take 60s+ in busy
    # network environments and dominates the test runtime.

    test "returns platforms unchanged when device_id is nil" do
      assert NativeBuild.narrow_platforms_for_device([:android, :ios], nil, no_devices()) ==
               [:android, :ios]
    end

    test "drops Android when device id is a 40-char physical iOS UDID" do
      # Old-style iPhone UDID (pre-Apple Silicon). Format-check fallback
      # picks this up even when not in the discovery list.
      udid = "abcdef0123456789abcdef0123456789abcdef01"

      assert NativeBuild.narrow_platforms_for_device([:android, :ios], udid, no_devices()) ==
               [:ios]
    end

    test "drops Android when device id is a 8-16 short physical iOS UDID" do
      # Modern Apple Silicon iPhone UDID format.
      udid = "00008110-001E1C3A34F8401E"

      assert NativeBuild.narrow_platforms_for_device([:android, :ios], udid, no_devices()) ==
               [:ios]
    end

    test "drops iOS when device id is an Android serial" do
      # Real Moto E serial form — letters + digits, no UUID structure.
      assert NativeBuild.narrow_platforms_for_device(
               [:android, :ios],
               "ZY22CRLMWK",
               no_devices()
             ) == [:android]

      assert NativeBuild.narrow_platforms_for_device(
               [:android, :ios],
               "emulator-5554",
               no_devices()
             ) == [:android]
    end

    test "drops iOS when device id is an Android adb-over-WiFi address" do
      assert NativeBuild.narrow_platforms_for_device(
               [:android, :ios],
               "10.0.0.17:5555",
               no_devices()
             ) == [:android]
    end

    test "returns empty list when device id contradicts explicit platform" do
      # User passed `--android` + an iOS device id. The narrowing strips
      # Android (because the id is iOS), and there's no iOS in the list to
      # build/deploy — so the result is empty. That's the correct safety
      # behaviour: don't silently flip to iOS when the user explicitly
      # asked for Android only.
      udid = "00008110-001E1C3A34F8401E"
      assert NativeBuild.narrow_platforms_for_device([:android], udid, no_devices()) == []

      # Mirror case: --ios + Android serial → iOS gets stripped, empty.
      assert NativeBuild.narrow_platforms_for_device([:ios], "ZY22CRLMWK", no_devices()) == []
    end

    test "preserves order of remaining platforms when narrowing" do
      # The list-subtraction implementation preserves the order of the
      # remaining elements. Pin that so future refactors that reach for
      # MapSet/Enum-based dedup don't accidentally re-order the outputs.
      assert NativeBuild.narrow_platforms_for_device(
               [:ios, :android],
               "ZY22CRLMWK",
               no_devices()
             ) == [:android]

      assert NativeBuild.narrow_platforms_for_device(
               [:android, :ios],
               "ZY22CRLMWK",
               no_devices()
             ) == [:android]
    end

    test "discovery hit on a sim UDID drops Android (even when format is ambiguous)" do
      # Simulator UDIDs use the same 36-char UUID format as physical
      # devices, so we *must* consult discovery to disambiguate. With
      # the device present in discovery as type :simulator, the iOS
      # branch is taken via Device.match_id?/2 — not the physical-UDID
      # format fallback (which would also return true here, but for the
      # wrong reason).
      sim_udid = "12345678-ABCD-1234-ABCD-1234567890AB"

      sim = %MobDev.Device{
        platform: :ios,
        type: :simulator,
        serial: sim_udid,
        name: "iPhone 17",
        status: :discovered
      }

      assert NativeBuild.narrow_platforms_for_device(
               [:android, :ios],
               sim_udid,
               fn -> [sim] end
             ) == [:ios]
    end

    test "discovery hit by display_id (8-char prefix) still drops Android" do
      # `mix mob.devices` prints a short display id (first 8 chars of
      # the sim UDID). Users sometimes paste that to --device. Device.match_id?/2
      # accepts it, so the discovery branch fires.
      sim_udid = "12345678-ABCD-1234-ABCD-1234567890AB"

      sim = %MobDev.Device{
        platform: :ios,
        type: :simulator,
        serial: sim_udid,
        name: "iPhone 17",
        status: :discovered
      }

      assert NativeBuild.narrow_platforms_for_device(
               [:android, :ios],
               "12345678",
               fn -> [sim] end
             ) == [:ios]
    end

    test "/2 form delegates to /3 with the real iOS discovery (smoke check)" do
      # Don't exercise the network — just confirm the no-op nil branch
      # still works through the public 2-arity entry that real callers
      # use (mix mob.deploy, native_build.build_all).
      assert NativeBuild.narrow_platforms_for_device([:android, :ios], nil) ==
               [:android, :ios]
    end
  end

  describe "fallback_entitlements_plist/3" do
    test "contains application-identifier and team-identifier" do
      xml = NativeBuild.fallback_entitlements_plist("TEAM1", "com.example.app")
      assert xml =~ "<string>TEAM1.com.example.app</string>"
      assert xml =~ "<string>TEAM1</string>"
    end

    test "contains get-task-allow" do
      xml = NativeBuild.fallback_entitlements_plist("T", "com.x.y")
      assert xml =~ "<key>get-task-allow</key>"
      assert xml =~ "<true/>"
    end

    test "omits aps-environment when not given" do
      xml = NativeBuild.fallback_entitlements_plist("T", "com.x.y")
      refute xml =~ "aps-environment"
    end

    test "omits aps-environment when nil is explicit" do
      xml = NativeBuild.fallback_entitlements_plist("T", "com.x.y", nil)
      refute xml =~ "aps-environment"
    end

    test "includes aps-environment development when given" do
      xml =
        NativeBuild.fallback_entitlements_plist("Q89CW299G8", "com.mob.pushlab", "development")

      assert xml =~ "<key>aps-environment</key>"
      assert xml =~ "<string>development</string>"
    end

    test "includes aps-environment production when given" do
      xml = NativeBuild.fallback_entitlements_plist("Q89CW299G8", "com.mob.pushlab", "production")
      assert xml =~ "<key>aps-environment</key>"
      assert xml =~ "<string>production</string>"
    end

    test "output is well-formed XML with a plist root" do
      xml = NativeBuild.fallback_entitlements_plist("T", "com.x.y", "development")
      assert xml =~ ~s(<?xml version="1.0" encoding="UTF-8"?>)
      assert xml =~ "<plist version="
      assert xml =~ "</plist>"
      assert xml =~ "<dict>"
      assert xml =~ "</dict>"
    end

    test "application-identifier key precedes aps-environment key" do
      xml = NativeBuild.fallback_entitlements_plist("T", "com.x.y", "development")
      app_id_pos = :binary.match(xml, "application-identifier") |> elem(0)
      aps_pos = :binary.match(xml, "aps-environment") |> elem(0)
      assert app_id_pos < aps_pos
    end
  end

  describe "device_entitlements_plist/3" do
    # What `mix mob.enable notifications` writes.
    @push_only """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>aps-environment</key>
        <string>development</string>
    </dict>
    </plist>
    """

    test "adds the signing keys a push-only file lacks, inside the root dict" do
      assert {:ok, xml, added} =
               NativeBuild.device_entitlements_plist(@push_only, "Q89CW299G8", "com.x.push")

      assert added == [
               "application-identifier",
               "com.apple.developer.team-identifier",
               "get-task-allow"
             ]

      assert xml =~ ~r{<key>aps-environment</key>\s*<string>development</string>}
      assert xml =~ ~r{<key>application-identifier</key>\s*<string>Q89CW299G8.com.x.push</string>}

      assert xml =~
               ~r{<key>com.apple.developer.team-identifier</key>\s*<string>Q89CW299G8</string>}

      assert xml =~ ~r{<key>get-task-allow</key>\s*<true/>\s*</dict>\s*</plist>\s*\z}
      assert [_, _] = String.split(xml, "</dict>")
    end

    test "keys the project sets win and are not duplicated" do
      project =
        String.replace(@push_only, "</dict>", """
            <key>get-task-allow</key>
            <false/>
            <key>application-identifier</key>
            <string>OTHER.com.x.push</string>
        </dict>\
        """)

      assert {:ok, xml, ["com.apple.developer.team-identifier"]} =
               NativeBuild.device_entitlements_plist(project, "T", "com.x.push")

      assert xml =~ "<false/>"
      assert xml =~ "<string>OTHER.com.x.push</string>"
      refute xml =~ "<string>T.com.x.push</string>"
      assert [_, _] = String.split(xml, "get-task-allow")
    end

    test "a complete file comes back unchanged" do
      full = NativeBuild.fallback_entitlements_plist("T", "com.x.y", "development")
      assert NativeBuild.device_entitlements_plist(full, "T", "com.x.y") == {:ok, full, []}
    end

    test "fills an empty root dict" do
      empty =
        ~s(<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict/>\n</plist>\n)

      assert {:ok, xml, [_, _, _]} = NativeBuild.device_entitlements_plist(empty, "T", "com.x.y")
      refute xml =~ "<dict/>"

      assert xml =~
               ~r{<dict>\n    <key>application-identifier</key>.*<true/>\n</dict>\n</plist>\n\z}s
    end

    test "only the root dict is extended, not a nested one" do
      nested =
        String.replace(@push_only, "</dict>", """
            <key>com.apple.developer.associated-domains</key>
            <dict>
                <key>x</key>
                <string>y</string>
            </dict>
        </dict>\
        """)

      assert {:ok, xml, _} = NativeBuild.device_entitlements_plist(nested, "T", "com.x.y")
      assert xml =~ ~r{<string>y</string>\s*</dict>\s*<key>application-identifier</key>}
    end

    test "a non-XML plist is reported, not mangled" do
      assert NativeBuild.device_entitlements_plist("bplist00\x00\x01", "T", "com.x.y") == :error
    end
  end

  # Stub iOS lister: returns no devices so tests exercise the
  # format-only fallback without hitting `MobDev.Discovery.IOS.list_devices/0`.
  defp no_devices, do: fn -> [] end

  # ── Pythonx integration ────────────────────────────────────────────────────

  describe "dep detection (deps_paths, not stale _build dirs — the MLX-404 lesson)" do
    test "__dep_in_project__/2 keys on deps_paths" do
      assert NativeBuild.__dep_in_project__(%{pythonx: "/deps/pythonx"}, :pythonx)
      refute NativeBuild.__dep_in_project__(%{}, :pythonx)
    end

    @tag :tmp_dir
    test "a leftover _build/dev/lib/<dep> dir no longer counts", %{tmp_dir: tmp} do
      File.mkdir_p!(Path.join([tmp, "_build", "dev", "lib", "pythonx", "ebin"]))
      # mob_dev itself deps neither pythonx nor emlx; the stale dir is ignored.
      refute NativeBuild.pythonx_in_project?(tmp)
      refute NativeBuild.emlx_in_project?(tmp)
    end
  end

  describe "python_apple_support_env/2" do
    test "returns empty list when pythonx not in project" do
      assert NativeBuild.python_apple_support_env(false, "/some/path") == []
    end

    test "returns PYTHON_APPLE_SUPPORT env var when pythonx is in project" do
      assert NativeBuild.python_apple_support_env(true, "/path/to/extracted") == [
               {"PYTHON_APPLE_SUPPORT", "/path/to/extracted"}
             ]
    end
  end

  # build_device.sh script generation removed in Phase 2 iter 13c — iOS
  # device build glue (mix compile, BEAM copies, NIF cross-compile, Pythonx
  # framework, EPMD patch, enif_keepalive, build_device.zig invocation) all
  # flow through MobDev.NativeBuild helpers now. The Pythonx detection
  # (`pythonx_in_project?/1` + `python_apple_support_env/2`) is still public
  # and tested in the surrounding describe block.

  # MOB-609: build.zig compiles the SQLite NIF only when it gets -Dexqlite_src,
  # and a libsqlite3_nif.so left in jniLibs/ by an earlier build with exqlite
  # would still be packaged. A build.zig from before MOB-609 requires the flag.
  @optional_src ~s|const exqlite_src = b.option([]const u8, "exqlite_src", "...") orelse "";|
  @required_src ~s|const exqlite_src = required(b, "exqlite_src", "Absolute path to deps/exqlite/c_src");|

  describe "android_exqlite_args/3" do
    setup do
      dir = Path.join(System.tmp_dir!(), "mob_609_jnilibs_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "libsqlite3_nif.so"), "stale")
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "without exqlite: no flag, and the old libsqlite3_nif.so is gone", %{dir: dir} do
      assert NativeBuild.android_exqlite_args(nil, dir, @optional_src) == {:ok, []}
      refute File.exists?(Path.join(dir, "libsqlite3_nif.so"))
    end

    test "without exqlite, a build.zig that requires the flag: an error saying how to update it",
         %{dir: dir} do
      assert {:error, message} = NativeBuild.android_exqlite_args(nil, dir, @required_src)
      assert message =~ "Update build.zig and CMakeLists.txt"
      assert message =~ "if (exqlite_src.len == 0) return;"
    end

    test "with exqlite: -Dexqlite_src, whatever the build.zig, and jniLibs left to it",
         %{dir: dir} do
      for src <- [@optional_src, @required_src] do
        assert NativeBuild.android_exqlite_args("/app/deps/exqlite/c_src", dir, src) ==
                 {:ok, ["-Dexqlite_src=/app/deps/exqlite/c_src"]}
      end

      assert File.exists?(Path.join(dir, "libsqlite3_nif.so"))
    end
  end

  describe "install_exqlite_decision/2" do
    setup do
      tmp =
        Path.join(System.tmp_dir!(), "mob_exqlite_decision_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, tmp: tmp}
    end

    test "no version → :noop (project doesn't depend on exqlite)", %{tmp: tmp} do
      assert NativeBuild.install_exqlite_decision(nil, tmp) == :noop
    end

    test "version locked + .app present → {:install, vsn}", %{tmp: tmp} do
      File.write!(Path.join(tmp, "exqlite.app"), "{application, exqlite, []}.")

      assert NativeBuild.install_exqlite_decision("0.36.0", tmp) == {:install, "0.36.0"}
    end

    test "version locked but .app missing → :stale (stale mix.lock guard)", %{tmp: tmp} do
      # Regression for pigeon's iOS-device deploy: mix.lock had exqlite
      # left over from a long-removed ecto_sqlite3 dep, but
      # _build/dev/lib/exqlite/ebin was never populated. The old code
      # crashed in File.cp!; the new code returns :stale and the
      # caller skips cleanly.
      refute File.exists?(Path.join(tmp, "exqlite.app"))

      assert NativeBuild.install_exqlite_decision("0.36.0", tmp) == :stale
    end
  end

  describe "wheel_has_native_extension?/1" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "mob_wheel_native_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, tmp: tmp}
    end

    test "returns false for a pure-Python wheel directory", %{tmp: tmp} do
      wheel = Path.join(tmp, "purepy")
      File.mkdir_p!(Path.join(wheel, "pkg"))
      File.write!(Path.join([wheel, "pkg", "__init__.py"]), "")
      File.write!(Path.join([wheel, "pkg", "thing.py"]), "x = 1\n")

      refute NativeBuild.wheel_has_native_extension?(wheel)
    end

    test "returns true for a wheel containing a top-level .so", %{tmp: tmp} do
      wheel = Path.join(tmp, "cffi")
      File.mkdir_p!(wheel)
      File.write!(Path.join(wheel, "_cffi_backend.so"), <<0>>)

      assert NativeBuild.wheel_has_native_extension?(wheel)
    end

    test "returns true for a .so nested several directories deep", %{tmp: tmp} do
      wheel = Path.join(tmp, "cryptography")
      File.mkdir_p!(Path.join([wheel, "cryptography", "hazmat", "bindings"]))
      File.write!(Path.join([wheel, "cryptography", "hazmat", "bindings", "_rust.so"]), <<0>>)

      assert NativeBuild.wheel_has_native_extension?(wheel)
    end

    test "returns false for an empty wheel directory", %{tmp: tmp} do
      wheel = Path.join(tmp, "empty")
      File.mkdir_p!(wheel)

      refute NativeBuild.wheel_has_native_extension?(wheel)
    end
  end

  describe "copy_ios_safe_project_python_wheels/2" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "mob_wheel_copy_#{System.unique_integer([:positive])}")
      wheels_dir = Path.join(tmp, "wheels")
      python_root = Path.join(tmp, "python")
      File.mkdir_p!(wheels_dir)
      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, tmp: tmp, wheels_dir: wheels_dir, python_root: python_root}
    end

    test "copies pure-Python wheels into site-packages", %{
      wheels_dir: wheels_dir,
      python_root: python_root
    } do
      seed_pure_wheel(wheels_dir, "rns")
      seed_pure_wheel(wheels_dir, "lxmf")

      assert :ok = NativeBuild.copy_ios_safe_project_python_wheels(python_root, wheels_dir)

      site_packages = Path.join([python_root, "lib", "python3.13", "site-packages"])
      assert File.dir?(Path.join(site_packages, "rns"))
      assert File.dir?(Path.join(site_packages, "lxmf"))
      assert File.read!(Path.join([site_packages, "rns", "marker.txt"])) == "from rns\n"
    end

    test "skips wheels containing native .so extensions", %{
      wheels_dir: wheels_dir,
      python_root: python_root
    } do
      seed_pure_wheel(wheels_dir, "rns")
      seed_native_wheel(wheels_dir, "cffi")
      seed_native_wheel(wheels_dir, "cryptography")

      ExUnit.CaptureIO.capture_io(fn ->
        NativeBuild.copy_ios_safe_project_python_wheels(python_root, wheels_dir)
      end)

      site_packages = Path.join([python_root, "lib", "python3.13", "site-packages"])
      assert File.dir?(Path.join(site_packages, "rns"))
      refute File.dir?(Path.join(site_packages, "cffi"))
      refute File.dir?(Path.join(site_packages, "cryptography"))
    end

    test "logs skip and copy decisions", %{
      wheels_dir: wheels_dir,
      python_root: python_root
    } do
      seed_pure_wheel(wheels_dir, "lxmf")
      seed_native_wheel(wheels_dir, "cryptography")

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          NativeBuild.copy_ios_safe_project_python_wheels(python_root, wheels_dir)
        end)

      assert output =~ "[ios-wheels] copied lxmf"
      assert output =~ "[ios-wheels] skipped wheel with native extensions"
      assert output =~ "cryptography"
    end

    test "ignores non-directory entries (stray files) in the wheels dir", %{
      wheels_dir: wheels_dir,
      python_root: python_root
    } do
      seed_pure_wheel(wheels_dir, "rns")
      File.write!(Path.join(wheels_dir, "README.md"), "not a wheel\n")

      assert :ok = NativeBuild.copy_ios_safe_project_python_wheels(python_root, wheels_dir)

      site_packages = Path.join([python_root, "lib", "python3.13", "site-packages"])
      assert File.dir?(Path.join(site_packages, "rns"))
      refute File.exists?(Path.join(site_packages, "README.md"))
    end

    test "is a no-op when wheels_dir does not exist", %{python_root: python_root, tmp: tmp} do
      missing = Path.join(tmp, "no_such_dir")

      assert :ok = NativeBuild.copy_ios_safe_project_python_wheels(python_root, missing)

      refute File.exists?(Path.join([python_root, "lib"]))
    end

    test "creates site-packages even when wheels_dir is empty", %{
      wheels_dir: wheels_dir,
      python_root: python_root
    } do
      assert :ok = NativeBuild.copy_ios_safe_project_python_wheels(python_root, wheels_dir)

      site_packages = Path.join([python_root, "lib", "python3.13", "site-packages"])
      assert File.dir?(site_packages)
    end
  end

  defp seed_pure_wheel(wheels_dir, name) do
    pkg = Path.join([wheels_dir, name, name])
    File.mkdir_p!(pkg)
    File.write!(Path.join(pkg, "__init__.py"), "")
    File.write!(Path.join(pkg, "marker.txt"), "from #{name}\n")
  end

  defp seed_native_wheel(wheels_dir, name) do
    pkg = Path.join([wheels_dir, name, name])
    File.mkdir_p!(pkg)
    File.write!(Path.join(pkg, "__init__.py"), "")
    File.write!(Path.join(pkg, "_ext.so"), <<0xCA, 0xFE, 0xBA, 0xBE>>)
  end

  describe "resolve_ios_sim_targets/1" do
    test "a frozen simulator list is accepted without discovery" do
      ids = ["SIM-A", "SIM-B"]
      assert NativeBuild.resolve_ios_sim_targets(ids) == {:ok, ids}
      assert NativeBuild.resolve_ios_sim_targets([]) == {:ok, []}
    end
  end

  # ── resolve_booted_udid/2 ───────────────────────────────────────────────
  #
  # Regression: `mix mob.deploy --native --device defd4bdc` failed at
  # `xcrun simctl install defd4bdc <app>` with `Invalid device:
  # defd4bdc` because the prefix was passed straight through to simctl,
  # which only accepts full UDIDs. The lookup now resolves any
  # case-insensitive prefix against the booted-sim list.

  describe "resolve_booted_udid/2" do
    # Shape matches `xcrun simctl list devices booted -j` output's
    # top-level "devices" map (string keys = runtime IDs, value =
    # list of sim dicts).
    defp by_runtime do
      %{
        "com.apple.CoreSimulator.SimRuntime.iOS-26-4" => [
          %{
            "udid" => "8A4250E9-B675-49CA-B143-A6C6D89B22AB",
            "name" => "iPhone 17 Pro",
            "state" => "Booted",
            "isAvailable" => true
          },
          %{
            "udid" => "DEFD4BDC-CA42-4CD2-93A1-62BE425E7A78",
            "name" => "iPhone 11 Pro Max",
            "state" => "Booted",
            "isAvailable" => true
          }
        ]
      }
    end

    test "nil device_id → first booted sim" do
      assert NativeBuild.resolve_booted_udid(by_runtime(), nil) ==
               "8A4250E9-B675-49CA-B143-A6C6D89B22AB"
    end

    test "8-char lowercase prefix matches the full UDID (user's repro)" do
      assert NativeBuild.resolve_booted_udid(by_runtime(), "defd4bdc") ==
               "DEFD4BDC-CA42-4CD2-93A1-62BE425E7A78"
    end

    test "8-char uppercase prefix also matches (case-insensitive)" do
      assert NativeBuild.resolve_booted_udid(by_runtime(), "DEFD4BDC") ==
               "DEFD4BDC-CA42-4CD2-93A1-62BE425E7A78"
    end

    test "full UDID passes through unchanged" do
      full = "DEFD4BDC-CA42-4CD2-93A1-62BE425E7A78"
      assert NativeBuild.resolve_booted_udid(by_runtime(), full) == full
    end

    test "no match → nil" do
      assert NativeBuild.resolve_booted_udid(by_runtime(), "12345678") == nil
    end

    test "empty booted list + nil device_id → nil" do
      assert NativeBuild.resolve_booted_udid(%{}, nil) == nil
    end

    test "empty booted list + given device_id → nil" do
      assert NativeBuild.resolve_booted_udid(%{}, "defd4bdc") == nil
    end

    test "shutdown sims are filtered out even if their UDID prefix matches" do
      # Defensive: simctl's `booted` filter already excludes shutdown
      # sims, but pin our own filter in case the caller passes a
      # broader listing.
      runtime = %{
        "iOS" => [
          %{
            "udid" => "DEFD4BDC-CA42-4CD2-93A1-62BE425E7A78",
            "name" => "iPhone 11 Pro Max",
            "state" => "Shutdown"
          }
        ]
      }

      assert NativeBuild.resolve_booted_udid(runtime, "defd4bdc") == nil
    end
  end

  describe "EPMD accept patch (GenericJam/mob#215, MOB-580)" do
    # The in-app EPMD of iOS dev builds hits EAGAIN on accept() after a screen
    # lock. Stock do_accept logs before switching on errno: with
    # otp-5c9c69fc's dbg_perror (errno not preserved) that exits the app, with
    # otp-d199a49a's it logs every retry and fills the phone. Both fixtures are
    # do_accept verbatim from those tarballs' erts/epmd/src/epmd_srv.c.
    @accept_5c9c69fc """
    static int do_accept(EpmdVars *g,int listensock)
    {
        int msgsock;
        struct EPMD_SOCKADDR_IN icli_addr; /* workaround for QNX bug - cannot */
        int icli_addr_len;            /* handle NULL pointers to accept.  */

        icli_addr_len = sizeof(icli_addr);

        msgsock = accept(listensock,(struct sockaddr*) &icli_addr,
    \t\t     (unsigned int*) &icli_addr_len);

        if (msgsock < 0) {
            dbg_perror(g,"error in accept");
            switch (errno) {
                case EAGAIN:
                case ECONNABORTED:
                case EINTR:
    \t            return EPMD_FALSE;
                default:
    \t            epmd_cleanup_exit(g,1);
            }
        }

        return conn_open(g,msgsock);
    }
    """

    @accept_d199a49a """
    static int do_accept(EpmdVars *g,int listensock)
    {
        int msgsock;
        struct EPMD_SOCKADDR_IN icli_addr; /* workaround for QNX bug - cannot */
        int icli_addr_len;            /* handle NULL pointers to accept.  */

        icli_addr_len = sizeof(icli_addr);

        msgsock = accept(listensock,(struct sockaddr*) &icli_addr,
    \t\t     (unsigned int*) &icli_addr_len);

        if (msgsock < 0) {
            dbg_perror(g,"error in accept");
            switch (errno) {
                case EAGAIN:
                case ECONNABORTED:
                case EINTR:
                case EMFILE:
                case ENFILE:
                    return EPMD_FALSE;
                default:
                    epmd_cleanup_exit(g,1);
            }
        }

        return conn_open(g,msgsock);
    }
    """

    @run_daemon_call """
        if (g->is_daemon)  {
    \trun_daemon(g);
        } else {
    \trun(g);
        }
    """

    # The patched do_accept's switch, split at `default:` into what a
    # transient error runs and what a fatal one runs.
    defp accept_paths(patched) do
      [_, switch] = String.split(patched, "switch (accept_errno) {\n")
      [transient, fatal] = String.split(switch, "default:\n")
      {transient, fatal}
    end

    defp transient_cases(transient) do
      "case (E[A-Z]+):"
      |> Regex.compile!()
      |> Regex.scan(transient, capture: :all_but_first)
      |> List.flatten()
    end

    test "otp-5c9c69fc: errno is read first and transient errors return quietly" do
      assert {:patched, out} = NativeBuild.patch_epmd_accept(@accept_5c9c69fc)

      [before_switch, _] = String.split(out, "switch (accept_errno)")
      refute before_switch =~ "dbg_perror"
      assert before_switch =~ "int accept_errno = errno;"

      {transient, fatal} = accept_paths(out)
      assert transient_cases(transient) == ~w(EAGAIN EWOULDBLOCK ECONNABORTED EINTR)
      assert transient =~ "#if defined(EWOULDBLOCK) && EWOULDBLOCK != EAGAIN\n"
      assert transient =~ "usleep(200000);\n                return EPMD_FALSE;"
      refute transient =~ "dbg_perror"

      assert fatal =~
               Regex.compile!(
                 ~S|errno = accept_errno;\n\s*dbg_perror\(g,"error in accept"\);\n\s*epmd_cleanup_exit\(g,1\);|
               )
    end

    test "otp-d199a49a: keeps the source's EMFILE and ENFILE as transient" do
      assert {:patched, out} = NativeBuild.patch_epmd_accept(@accept_d199a49a)
      {transient, fatal} = accept_paths(out)

      assert transient_cases(transient) ==
               ~w(EAGAIN EWOULDBLOCK ECONNABORTED EINTR EMFILE ENFILE)

      refute transient =~ "dbg_perror"
      assert fatal =~ ~s|dbg_perror(g,"error in accept");|
    end

    test "only the error block changes" do
      for src <- [@accept_5c9c69fc, @accept_d199a49a] do
        {:patched, out} = NativeBuild.patch_epmd_accept(src)
        [head, _] = String.split(src, "    if (msgsock < 0) {")
        [_, tail] = String.split(src, "    }\n    }\n", parts: 2)
        assert String.starts_with?(out, head <> "    if (msgsock < 0) {\n")
        assert String.ends_with?(out, "    }\n    }\n" <> tail)
      end
    end

    test "guard_epmd_run_daemon/1 guards the call site, not fooled by the definition's guard" do
      # Upstream epmd.c already wraps run_daemon's definition in
      # `#ifndef NO_DAEMON`; reading that as "patched" left the link broken
      # (MOB-493).
      src =
        @run_daemon_call <>
          "\n#ifndef NO_DAEMON\nstatic void run_daemon(EpmdVars *g)\n{\n}\n#endif\n"

      assert {:patched, out} = NativeBuild.guard_epmd_run_daemon(src)

      assert out =~
               "    if (g->is_daemon)  {\n#ifndef NO_DAEMON\n\trun_daemon(g);\n#endif\n    } else {\n"

      assert {:already, ^out} = NativeBuild.guard_epmd_run_daemon(out)

      assert {:no_match, "int main(void) {}\n"} =
               NativeBuild.guard_epmd_run_daemon("int main(void) {}\n")
    end

    test "idempotent: a patched source is left as it is" do
      for src <- [@accept_5c9c69fc, @accept_d199a49a] do
        {:patched, out} = NativeBuild.patch_epmd_accept(src)
        assert {:already, ^out} = NativeBuild.patch_epmd_accept(out)
      end
    end

    test "no_match when do_accept no longer has the stock shape" do
      # The reporter's hand fix: dbg_perror already moved to the fatal path.
      moved =
        @accept_d199a49a
        |> String.replace(~s|        dbg_perror(g,"error in accept");\n|, "")
        |> String.replace(
          "default:\n",
          ~s|default:\n                dbg_perror(g,"error in accept");\n|
        )

      assert {:no_match, ^moved} = NativeBuild.patch_epmd_accept(moved)

      assert {:no_match, "int main(void) {}\n"} =
               NativeBuild.patch_epmd_accept("int main(void) {}\n")
    end

    @tag :tmp_dir
    test "patch_epmd_source/1 patches both files once, and fails loudly on a mismatch", %{
      tmp_dir: tmp_dir
    } do
      src_dir = Path.join(tmp_dir, "erts/epmd/src")
      File.mkdir_p!(src_dir)
      epmd_c = Path.join(src_dir, "epmd.c")
      epmd_srv_c = Path.join(src_dir, "epmd_srv.c")
      File.write!(epmd_c, @run_daemon_call)
      File.write!(epmd_srv_c, @accept_5c9c69fc)

      ExUnit.CaptureIO.capture_io(fn -> assert :ok = NativeBuild.patch_epmd_source(tmp_dir) end)
      patched = {File.read!(epmd_c), File.read!(epmd_srv_c)}
      assert elem(patched, 0) =~ "#ifndef NO_DAEMON\n\trun_daemon(g);\n#endif\n"
      assert elem(patched, 1) =~ "switch (accept_errno)"

      assert ExUnit.CaptureIO.capture_io(fn ->
               assert :ok = NativeBuild.patch_epmd_source(tmp_dir)
             end) == ""

      assert {File.read!(epmd_c), File.read!(epmd_srv_c)} == patched

      File.write!(epmd_srv_c, "static int do_accept(EpmdVars *g,int listensock) {}\n")
      assert {:error, msg} = NativeBuild.patch_epmd_source(tmp_dir)
      assert msg =~ "epmd_srv.c patch pattern did not match"
    end

    # Compiles do_accept with stubs and runs it on each errno. dbg_perror
    # zeroes errno the way otp-5c9c69fc's could, so the unpatched source shows
    # the exit the issue reports.
    @accept_harness """
    #include <errno.h>
    #include <stdio.h>
    #include <unistd.h>
    #include <netinet/in.h>
    #include <sys/socket.h>
    #define EPMD_FALSE 0
    #define EPMD_SOCKADDR_IN sockaddr_in
    #define accept fake_accept
    typedef struct { int unused; } EpmdVars;
    static int next_errno, perror_calls, perror_errno, exit_calls;
    static int fake_accept(int s, struct sockaddr *a, unsigned int *l) {
        (void)s; (void)a; (void)l; errno = next_errno; return -1;
    }
    static void dbg_perror(EpmdVars *g, const char *msg) {
        (void)g; (void)msg; perror_calls++; perror_errno = errno; errno = 0;
    }
    static void epmd_cleanup_exit(EpmdVars *g, int code) { (void)g; (void)code; exit_calls++; }
    static int conn_open(EpmdVars *g, int fd) { (void)g; (void)fd; return 1; }
    DO_ACCEPT
    int main(void) {
        const char *names[] = {"EAGAIN", "EWOULDBLOCK", "ECONNABORTED", "EINTR", "EBADF"};
        int codes[] = {EAGAIN, EWOULDBLOCK, ECONNABORTED, EINTR, EBADF};
        for (int i = 0; i < 5; i++) {
            EpmdVars g;
            next_errno = codes[i]; perror_calls = 0; perror_errno = 0; exit_calls = 0;
            int r = do_accept(&g, 3);
            printf("%s %d %d %d %d\\n", names[i], r, perror_calls, perror_errno == codes[i], exit_calls);
        }
        return 0;
    }
    """

    defp run_accept_harness(tmp_dir, do_accept) do
      c = Path.join(tmp_dir, "accept.c")
      bin = Path.join(tmp_dir, "accept")
      File.write!(c, String.replace(@accept_harness, "DO_ACCEPT", do_accept))
      {out, 0} = System.cmd("cc", ["-Wall", "-Werror", "-o", bin, c], stderr_to_stdout: true)
      assert out == ""
      {out, 0} = System.cmd(bin, [])

      for line <- String.split(out, "\n", trim: true), into: %{} do
        [name | nums] = String.split(line)
        {name, Enum.map(nums, &String.to_integer/1)}
      end
    end

    @tag :tmp_dir
    test "patched do_accept compiles and behaves: quiet retry, logged exit only when fatal", %{
      tmp_dir: tmp_dir
    } do
      # [return, dbg_perror calls, dbg_perror saw the accept errno, exits].
      # Unpatched, EAGAIN is logged, errno is lost, and EPMD exits.
      assert %{"EAGAIN" => [1, 1, 1, 1]} = run_accept_harness(tmp_dir, @accept_5c9c69fc)

      for src <- [@accept_5c9c69fc, @accept_d199a49a] do
        {:patched, patched} = NativeBuild.patch_epmd_accept(src)
        results = run_accept_harness(tmp_dir, patched)

        for errno <- ~w(EAGAIN EWOULDBLOCK ECONNABORTED EINTR) do
          assert results[errno] == [0, 0, 0, 0], "#{errno}: #{inspect(results[errno])}"
        end

        assert results["EBADF"] == [1, 1, 1, 1]
      end
    end
  end

  describe "generate_erl_errno_compat_stub/1" do
    # This shim is load-bearing for iOS device builds — the link will
    # fail with `Undefined symbols: _erl_errno_id_unknown` without it.
    # See the function's docstring for the full diagnosis. The tests
    # below exist specifically so an agent (or human) who concludes
    # "this shim looks obsolete" hits a red test rather than a
    # broken iOS device build.

    setup do
      build_dir =
        Path.join(System.tmp_dir!(), "errno_compat_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(build_dir)
      on_exit(fn -> File.rm_rf!(build_dir) end)
      {:ok, build_dir: build_dir}
    end

    test "writes erl_errno_id_compat.c into the build dir", %{build_dir: build_dir} do
      assert :ok = NativeBuild.generate_erl_errno_compat_stub(build_dir)
      assert File.exists?(Path.join(build_dir, "erl_errno_id_compat.c"))
    end

    test "the shim defines erl_errno_id_unknown weakly", %{build_dir: build_dir} do
      :ok = NativeBuild.generate_erl_errno_compat_stub(build_dir)
      contents = File.read!(Path.join(build_dir, "erl_errno_id_compat.c"))

      # `weak` is what lets a future OTP tarball that ships the real
      # symbol take precedence without a duplicate-symbol error. If
      # this assertion is failing because someone changed it to a
      # strong definition, that breaks the forward-compatibility path.
      assert contents =~ "__attribute__((weak))"
      assert contents =~ "erl_errno_id_unknown"
    end

    test "the shim returns a non-empty string so callers see a valid C-string", %{
      build_dir: build_dir
    } do
      :ok = NativeBuild.generate_erl_errno_compat_stub(build_dir)
      contents = File.read!(Path.join(build_dir, "erl_errno_id_compat.c"))

      # The return value flows through BEAM error reporting (errno
      # → atom). Returning NULL would crash the formatter.
      assert contents =~ ~s|return "unknown"|
    end
  end

  describe "classify_project_nif/2,3" do
    # Pins the source-classification logic that decides whether a
    # project-side NIF gets the C wiring path, the Rust cross-compile +
    # link path, or no native wiring at all (Elixir-only stub). Issue #18.
    #
    # The 2-arg form takes the project root explicitly so tests don't
    # have to File.cd! (which mutates global OS-process state and races
    # with other async tests).

    setup do
      tmp = Path.join(System.tmp_dir!(), "classify_nif_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, tmp: tmp}
    end

    test "finds C source at c_src/<name>.c", %{tmp: tmp} do
      c_path = Path.join(tmp, "c_src/foo.c")
      File.mkdir_p!(Path.dirname(c_path))
      File.write!(c_path, "")

      assert {:c, ^c_path} = NativeBuild.classify_project_nif(%{module: :foo}, tmp)
    end

    test "finds Rust manifest at native/<name>/Cargo.toml", %{tmp: tmp} do
      cargo_path = Path.join(tmp, "native/foo/Cargo.toml")
      File.mkdir_p!(Path.dirname(cargo_path))
      File.write!(cargo_path, "")

      assert {:rust, ^cargo_path} = NativeBuild.classify_project_nif(%{module: :foo}, tmp)
    end

    test "finds a Rust crate one of the given dependencies ships", %{tmp: tmp} do
      # A path dep (or a custom MIX_DEPS_PATH) is not under <root>/deps.
      dep = Path.join(tmp, "elsewhere/some_dep")
      cargo_path = Path.join(dep, "native/foo/Cargo.toml")
      File.mkdir_p!(Path.dirname(cargo_path))
      File.write!(cargo_path, "")
      other_dep = Path.join(tmp, "elsewhere/other_dep")
      File.mkdir_p!(other_dep)

      assert {:rust, ^cargo_path} =
               NativeBuild.classify_project_nif(%{module: :foo}, tmp, [other_dep, dep])

      assert NativeBuild.rust_nif_archive("/b/mob_rust_nifs/foo", "foo", "aarch64-apple-ios") ==
               "/b/mob_rust_nifs/foo/aarch64-apple-ios/release/libfoo.a"

      # The project's own crate wins over a dep's.
      own = Path.join(tmp, "native/foo/Cargo.toml")
      File.mkdir_p!(Path.dirname(own))
      File.write!(own, "")
      assert {:rust, ^own} = NativeBuild.classify_project_nif(%{module: :foo}, tmp, [dep])
    end

    test "two dependencies shipping the same crate name is an error", %{tmp: tmp} do
      deps =
        for d <- ~w(a b) do
          dir = Path.join(tmp, "deps/#{d}")
          File.mkdir_p!(Path.join(dir, "native/foo"))
          File.write!(Path.join(dir, "native/foo/Cargo.toml"), "")
          dir
        end

      assert_raise Mix.Error, ~r/more than one dependency ships native\/foo/, fn ->
        NativeBuild.classify_project_nif(%{module: :foo}, tmp, deps)
      end
    end

    test "the 2-arity form searches the project's resolved path deps", %{tmp: tmp} do
      # A path dep lives outside <root>/deps; only Mix.Project.deps_paths/0
      # knows where it is.
      host = Path.join(tmp, "host")
      dep = Path.join(tmp, "elsewhere/rdep")
      cargo_path = Path.join(dep, "native/foo/Cargo.toml")
      File.mkdir_p!(Path.dirname(cargo_path))
      File.write!(cargo_path, "")
      suffix = System.unique_integer([:positive])

      File.write!(Path.join(dep, "mix.exs"), """
      defmodule RDep#{suffix}.MixProject do
        use Mix.Project
        def project, do: [app: :rdep, version: "0.1.0"]
      end
      """)

      File.mkdir_p!(host)

      File.write!(Path.join(host, "mix.exs"), """
      defmodule Host#{suffix}.MixProject do
        use Mix.Project
        def project, do: [app: :host, version: "0.1.0", deps: [{:rdep, path: "../elsewhere/rdep"}]]
      end
      """)

      # on_clean_slate makes the fixture the top-level project; nested under
      # mob_dev's own project, Mix resolves its deps from mob_dev's cache.
      result =
        Mix.ProjectStack.on_clean_slate(fn ->
          Mix.Project.in_project(:"host#{suffix}", host, fn _ ->
            NativeBuild.classify_project_nif(%{module: :foo}, host)
          end)
        end)

      assert {:rust, found} = result
      # deps_paths resolves symlinks (macOS /var → /private/var).
      assert String.ends_with?(found, Path.relative_to(cargo_path, Path.dirname(tmp)))
    end

    test "nif_dep_dirs/2 searches no deps for a plugin's own NIF" do
      dirs_for = NativeBuild.nif_dep_dirs([%{module: :plugin_nif}], ["/deps/a"])
      assert dirs_for.(%{module: :plugin_nif}) == []
      assert dirs_for.(%{module: :host_nif}) == ["/deps/a"]
    end

    test "the project's own Zig NIF wins over a dependency's crate", %{tmp: tmp} do
      dep = Path.join(tmp, "deps/d")
      File.mkdir_p!(Path.join(dep, "native/foo"))
      File.write!(Path.join(dep, "native/foo/Cargo.toml"), "")
      Application.put_env(:mob_dev, :__app_name__, :zapp)
      on_exit(fn -> Application.delete_env(:mob_dev, :__app_name__) end)
      stub = Path.join(tmp, "lib/zapp/nifs/foo.ex")
      File.mkdir_p!(Path.dirname(stub))
      File.write!(stub, "defmodule Foo do\n  use Zig, otp_app: :zapp\nend\n")

      assert {:zig, _} = NativeBuild.classify_project_nif(%{module: :foo}, tmp, [dep])
    end

    test "C wins if both exist (user has explicitly written C)", %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, "c_src"))
      File.mkdir_p!(Path.join(tmp, "native/foo"))
      File.write!(Path.join(tmp, "c_src/foo.c"), "")
      File.write!(Path.join(tmp, "native/foo/Cargo.toml"), "")

      assert {:c, _} = NativeBuild.classify_project_nif(%{module: :foo}, tmp)
    end

    test "elixir_only when neither C nor Rust source exists", %{tmp: tmp} do
      # Stub-only NIF (the `--type elixir-only` from mob.add_nif).
      # No native wiring — the Elixir module just raises nif_error.
      assert :elixir_only = NativeBuild.classify_project_nif(%{module: :no_native}, tmp)
    end
  end

  describe "project_nif_zig_args/1" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "project_nif_args_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      old_static_nifs = Application.get_env(:mob_dev, :static_nifs)
      cwd = File.cwd!()

      on_exit(fn ->
        if is_nil(old_static_nifs) do
          Application.delete_env(:mob_dev, :static_nifs)
        else
          Application.put_env(:mob_dev, :static_nifs, old_static_nifs)
        end

        File.cd!(cwd)
        File.rm_rf!(tmp)
      end)

      File.cd!(tmp)
      :ok
    end

    test "adds per-ABI extra static archives to project_rust_libs, and no per-NIF guard flag" do
      Application.put_env(:mob_dev, :static_nifs, [
        %{
          module: :ghostty_vt,
          archs: [:android_arm64],
          guard: "MOB_STATIC_GHOSTTY_VT_NIF",
          extra_static_libs: %{
            android_arm64: "native/ghostty_vt/lib-android-arm64/libghostty-vt.a"
          }
        }
      ])

      assert {:ok, args} = NativeBuild.project_nif_zig_args(:android_arm64)

      expected_lib = Path.expand("native/ghostty_vt/lib-android-arm64/libghostty-vt.a")
      assert "-Dproject_rust_libs=#{expected_lib}" in args
      # mob_new's build files declare no `<module>_static` option, so zig would
      # reject it as an invalid option (MOB-376); the driver table selects the
      # entry by target arch instead.
      refute Enum.any?(args, &String.contains?(&1, "_static"))
    end

    test "does not add extra static archives on non-matching ABIs" do
      Application.put_env(:mob_dev, :static_nifs, [
        %{
          module: :ghostty_vt,
          archs: [:android_arm64],
          guard: "MOB_STATIC_GHOSTTY_VT_NIF",
          extra_static_libs: %{
            android_arm64: "native/ghostty_vt/lib-android-arm64/libghostty-vt.a"
          }
        }
      ])

      assert {:ok, args} = NativeBuild.project_nif_zig_args(:android_arm32)

      assert "-Dproject_rust_libs=" in args
      refute Enum.any?(args, &String.contains?(&1, "_static"))
    end

    test "iOS device: C source, guard and per-ABI archive are the same data the zig args and the release use (MOB-373)" do
      File.mkdir_p!("c_src")
      File.write!("c_src/fastmath.c", "/* NIF */")

      Application.put_env(:mob_dev, :static_nifs, [
        %{module: :fastmath, archs: [:ios]},
        %{
          module: :vendor_vt,
          archs: [:ios_device],
          guard: "MOB_STATIC_VENDOR_VT_NIF",
          extra_static_libs: %{ios_device: "native/vendor_vt/libvendor-vt.a"}
        }
      ])

      assert {:ok, inputs} = NativeBuild.project_nif_build_inputs(:ios_device)
      assert inputs.c_sources == [{"fastmath", Path.expand("c_src/fastmath.c")}]
      assert inputs.static_libs == [Path.expand("native/vendor_vt/libvendor-vt.a")]
      assert [%{module: :vendor_vt, guard: "MOB_STATIC_VENDOR_VT_NIF"}] = inputs.guarded

      assert {:ok, args} = NativeBuild.project_nif_zig_args(:ios_device)
      assert "-Dproject_c_nifs=fastmath" in args
      assert "-Dproject_rust_libs=#{Path.expand("native/vendor_vt/libvendor-vt.a")}" in args
      refute Enum.any?(args, &String.contains?(&1, "_static"))
    end
  end

  # ── NxEigen integration helpers ──────────────────────────────────────────
  # Pure functions — no toolchain or filesystem touched.

  describe "nxeigen_zig_args_ios/1" do
    test "nil → no flags (NxEigen not in this build)" do
      assert NativeBuild.nxeigen_zig_args_ios(nil) == []
    end

    test "archive path → -Dnxeigen_static=true + -Dnxeigen_dir=<dirname>" do
      args = NativeBuild.nxeigen_zig_args_ios("/some/build/ios_sim/libnx_eigen.a")
      assert args == ["-Dnxeigen_static=true", "-Dnxeigen_dir=/some/build/ios_sim"]
    end

    test "uses dirname (not full path) so the template's `{nxeigen_dir}/libnx_eigen.a` resolves" do
      args = NativeBuild.nxeigen_zig_args_ios("/x/libnx_eigen.a")
      assert "-Dnxeigen_dir=/x" in args
      refute Enum.any?(args, &String.contains?(&1, "libnx_eigen.a"))
    end
  end

  describe "nxeigen_zig_args_android/1" do
    test "nil → no flags" do
      assert NativeBuild.nxeigen_zig_args_android(nil) == []
    end

    test "archive path → -Dnxeigen_static=true + -Dnxeigen_lib=<full path>" do
      # Android passes the full per-ABI archive path (not dirname) so a
      # single zig invocation can target one ABI's lib precisely. Two
      # ABI builds → two different `nxeigen_lib` values.
      args = NativeBuild.nxeigen_zig_args_android("/build/android_arm64/libnx_eigen.a")
      assert args == ["-Dnxeigen_static=true", "-Dnxeigen_lib=/build/android_arm64/libnx_eigen.a"]
    end

    test "iOS uses dir, Android uses lib — they differ for the same archive" do
      # Regression guard: the two flag shapes are intentionally
      # asymmetric. iOS templates expect a directory because the link
      # uses `{nxeigen_dir}/libnx_eigen.a`; Android templates expect
      # the per-ABI lib path directly.
      ios = NativeBuild.nxeigen_zig_args_ios("/x/libnx_eigen.a")
      android = NativeBuild.nxeigen_zig_args_android("/x/libnx_eigen.a")
      refute ios == android
    end
  end

  describe "plugin_static_lib_args/1" do
    test "empty list → no flag (so pre-plugin build.zig isn't passed an unknown -D)" do
      assert NativeBuild.plugin_static_lib_args([]) == []
    end

    test "one archive → -Dplugin_static_libs=<path>" do
      assert NativeBuild.plugin_static_lib_args(["/b/android_arm64/libnx_eigen_nif.a"]) ==
               ["-Dplugin_static_libs=/b/android_arm64/libnx_eigen_nif.a"]
    end

    test "multiple archives → one comma-joined flag" do
      args = NativeBuild.plugin_static_lib_args(["/b/liba.a", "/b/libb.a"])
      assert args == ["-Dplugin_static_libs=/b/liba.a,/b/libb.a"]
    end
  end

  describe "android_abi_to_cpp_target/1" do
    test "arm64 ABI strings → :android_arm64" do
      assert NativeBuild.android_abi_to_cpp_target("arm64-v8a") == :android_arm64
      assert NativeBuild.android_abi_to_cpp_target("arm64") == :android_arm64
    end

    test "arm32 ABI strings → :android_arm32" do
      assert NativeBuild.android_abi_to_cpp_target("armeabi-v7a") == :android_arm32
      assert NativeBuild.android_abi_to_cpp_target("arm32") == :android_arm32
    end

    test "x86_64 → :android_x86_64 (the emulator ABI)" do
      assert NativeBuild.android_abi_to_cpp_target("x86_64") == :android_x86_64
      assert :android_x86_64 in MobDev.Plugin.CppArchive.targets()
    end

    test "unknown ABI strings → nil" do
      assert NativeBuild.android_abi_to_cpp_target("riscv64") == nil
      assert NativeBuild.android_abi_to_cpp_target("") == nil
      assert NativeBuild.android_abi_to_cpp_target("x86") == nil
    end
  end

  describe "nxeigen_provided_by_plugin?/0" do
    test "false when no cpp_archive plugin provides nx_eigen_nif_init (mob_dev's own env)" do
      # mob_dev activates no plugins, so the legacy core NxEigen build stays the
      # active path. (Guards the coexistence logic; the plugin-present case is
      # covered by Merge.static_archives tests.)
      refute NativeBuild.nxeigen_provided_by_plugin?()
    end
  end

  # ── install_nx_eigen_otp_lib — filesystem integration ────────────────────

  describe "install_nx_eigen_otp_lib/1 (and stage_empty_priv_otp_lib/2)" do
    setup do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "mobdev_install_nxeigen_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)
      {:ok, tmp: tmp}
    end

    test "no-op when neither dep ebin exists in the build path", %{tmp: otp_root} do
      # No _build dir at all — should silently no-op (the function isn't
      # required to fail when a project just doesn't have the deps).
      assert :ok =
               NativeBuild.install_nx_eigen_otp_lib(otp_root, Path.join(otp_root, "_build/dev"))

      refute File.dir?(Path.join([otp_root, "lib"]))
    end

    test "stages a single dep into <otp_root>/lib/<app>-<vsn>/{ebin,priv}", %{tmp: otp_root} do
      project = setup_project_with_dep("nx_eigen", "1.2.3")

      NativeBuild.stage_empty_priv_otp_lib(otp_root, "nx_eigen", dev_build(project))

      lib_dir = Path.join([otp_root, "lib", "nx_eigen-1.2.3"])
      assert File.dir?(lib_dir)
      assert File.dir?(Path.join(lib_dir, "ebin"))
      # priv MUST exist (so :code.priv_dir/1 returns a path), and MUST
      # be empty (the .a is statically linked into the main binary).
      assert File.dir?(Path.join(lib_dir, "priv"))
      assert File.ls!(Path.join(lib_dir, "priv")) == []

      # .beam files copied through.
      assert File.exists?(Path.join([lib_dir, "ebin", "Elixir.NxEigen.NIF.beam"]))
      # .app file copied through too.
      assert File.exists?(Path.join([lib_dir, "ebin", "nx_eigen.app"]))
    end

    test "is idempotent — re-staging the same app overwrites without duplicating", %{
      tmp: otp_root
    } do
      project = setup_project_with_dep("nx_eigen", "1.2.3")

      NativeBuild.stage_empty_priv_otp_lib(otp_root, "nx_eigen", dev_build(project))
      NativeBuild.stage_empty_priv_otp_lib(otp_root, "nx_eigen", dev_build(project))

      # Still exactly one lib dir; ebin still has the same contents.
      lib_dirs = File.ls!(Path.join(otp_root, "lib"))
      assert lib_dirs == ["nx_eigen-1.2.3"]
    end

    test "reads the given build path, not _build/dev (MIX_ENV=prod release)", %{tmp: otp_root} do
      project = setup_project_with_dep("nx_eigen", "1.2.3")
      prod_ebin = Path.join([project, "_build", "prod", "lib", "nx_eigen", "ebin"])
      File.mkdir_p!(prod_ebin)
      File.cp_r!(Path.join([dev_build(project), "lib", "nx_eigen", "ebin"]), prod_ebin)
      File.rm_rf!(dev_build(project))

      NativeBuild.install_nx_eigen_otp_lib(otp_root, Path.join([project, "_build", "prod"]))

      assert File.exists?(
               Path.join([otp_root, "lib", "nx_eigen-1.2.3", "ebin", "Elixir.NxEigen.NIF.beam"])
             )
    end

    test "stage_empty_priv_otp_lib defaults to Mix.Project.build_path/0", %{tmp: otp_root} do
      project = setup_project_with_dep("nx_eigen", "1.2.3", "prod")
      set_mix_build_path(prod_build(project))

      NativeBuild.stage_empty_priv_otp_lib(otp_root, "nx_eigen")

      assert File.exists?(
               Path.join([otp_root, "lib", "nx_eigen-1.2.3", "ebin", "Elixir.NxEigen.NIF.beam"])
             )
    end

    test "install_nx_eigen_otp_lib defaults to Mix.Project.build_path/0", %{tmp: otp_root} do
      project = setup_project_with_dep("nx_eigen", "1.2.3", "prod")
      _ = setup_dep_in_project(project, "fine", "0.5.0", "prod")
      set_mix_build_path(prod_build(project))

      NativeBuild.install_nx_eigen_otp_lib(otp_root)

      assert Enum.sort(File.ls!(Path.join(otp_root, "lib"))) ==
               ["fine-0.5.0", "nx_eigen-1.2.3"]
    end

    test "install_nx_eigen_otp_lib stages BOTH nx_eigen + fine", %{tmp: otp_root} do
      # Both deps need staging because Fine is the C++ binding helper;
      # any code that consults `:code.priv_dir(:fine)` would crash on
      # the same `:bad_name` pattern without it.
      project = setup_project_with_dep("nx_eigen", "1.2.3")
      _ = setup_dep_in_project(project, "fine", "0.5.0")

      NativeBuild.install_nx_eigen_otp_lib(otp_root, dev_build(project))

      lib_dirs = Enum.sort(File.ls!(Path.join(otp_root, "lib")))
      assert lib_dirs == ["fine-0.5.0", "nx_eigen-1.2.3"]
    end

    # Helper: build a fake project containing _build/<env>/lib/<app>/ebin/
    # with one .beam + a .app file the staging code expects.
    defp setup_project_with_dep(app, vsn, env \\ "dev") do
      tmp = Path.join(System.tmp_dir!(), "mobdev_proj_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)
      setup_dep_in_project(tmp, app, vsn, env)
      tmp
    end

    defp dev_build(project), do: Path.join([project, "_build", "dev"])
    defp prod_build(project), do: Path.join([project, "_build", "prod"])

    defp setup_dep_in_project(project, app, vsn, env \\ "dev") do
      ebin = Path.join([project, "_build", env, "lib", app, "ebin"])
      File.mkdir_p!(ebin)

      File.write!(
        Path.join(ebin, "Elixir.#{Macro.camelize(app)}.NIF.beam"),
        "FAKE_BEAM_BYTES"
      )

      File.write!(
        Path.join(ebin, "#{app}.app"),
        ~s({application,#{app},[{vsn,"#{vsn}"},{description,"test"}]}.)
      )

      project
    end

    defp set_mix_build_path(path) do
      previous = System.get_env("MIX_BUILD_PATH")
      System.put_env("MIX_BUILD_PATH", path)
      on_exit(fn -> restore_env("MIX_BUILD_PATH", previous) end)
    end
  end

  describe "install_pythonx_otp_lib_android/1" do
    @describetag :tmp_dir

    test "stages Pythonx from Mix.Project.build_path/0", %{tmp_dir: dir} do
      build_path = Path.join([dir, "_build", "prod"])
      ebin = Path.join([build_path, "lib", "pythonx", "ebin"])
      otp_dir = Path.join(dir, "otp")
      app_content = ~s({application,pythonx,[{vsn,"0.5.1"}]}.)
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "Elixir.Pythonx.beam"), "pythonx beam")
      File.write!(Path.join(ebin, "pythonx.app"), app_content)
      set_mix_build_path(build_path)

      assert NativeBuild.pythonx_ebin() == ebin
      assert :ok = NativeBuild.install_pythonx_otp_lib_android(otp_dir)

      staged_lib = Path.join([otp_dir, "lib", "pythonx-0.5.1"])
      staged_ebin = Path.join(staged_lib, "ebin")
      assert File.read!(Path.join(staged_ebin, "Elixir.Pythonx.beam")) == "pythonx beam"
      assert File.read!(Path.join(staged_ebin, "pythonx.app")) == app_content
      assert File.dir?(Path.join(staged_lib, "priv"))
    end
  end

  # ── maybe_bundle_mlx_metallib/1 ──────────────────────────────────────────
  # Copies mlx.metallib (the precompiled Metal GPU kernels) out of mob's
  # MLX cache into the .app bundle so MLX's load_colocated_library can
  # find it next to the running binary. No-op when the cached bundle is
  # CPU-only (no metallib in the staged tarball).

  describe "maybe_bundle_mlx_metallib/2" do
    setup do
      tmp =
        Path.join(System.tmp_dir!(), "mob_metallib_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp)

      original_cache = System.get_env("MOB_CACHE_DIR")
      original_local = System.get_env("MOB_MLX_LOCAL_TARBALL_DIR")

      on_exit(fn ->
        File.rm_rf!(tmp)
        restore_env("MOB_CACHE_DIR", original_cache)
        restore_env("MOB_MLX_LOCAL_TARBALL_DIR", original_local)
      end)

      {:ok, tmp: tmp}
    end

    test "copies mlx.metallib into the .app when the cached bundle ships one", %{tmp: tmp} do
      app_path = Path.join(tmp, "Test.app")
      File.mkdir_p!(app_path)

      stage_mlx_cache(tmp, with_metallib: true)

      assert :ok = NativeBuild.maybe_bundle_mlx_metallib(app_path, true)
      copied = Path.join(app_path, "mlx.metallib")
      assert File.regular?(copied)
      assert File.read!(copied) == "stub-metallib-bytes"
    end

    test "no-op when the cached bundle is CPU-only (no metallib)", %{tmp: tmp} do
      app_path = Path.join(tmp, "Test.app")
      File.mkdir_p!(app_path)

      stage_mlx_cache(tmp, with_metallib: false)

      assert :ok = NativeBuild.maybe_bundle_mlx_metallib(app_path, true)
      refute File.exists?(Path.join(app_path, "mlx.metallib"))
    end

    test "no-op without emlx: never reads the MLX cache, even one that ships a metallib",
         %{tmp: tmp} do
      # MOB-282: apps without emlx must not trigger an MLX download. A staged
      # cache with a metallib would be copied if ensure_ios_device/0 ran.
      app_path = Path.join(tmp, "Test.app")
      File.mkdir_p!(app_path)

      stage_mlx_cache(tmp, with_metallib: true)

      assert :ok = NativeBuild.maybe_bundle_mlx_metallib(app_path, false)
      refute File.exists?(Path.join(app_path, "mlx.metallib"))
    end
  end

  # Stage a fake MLX cache + local tarball under tmp/. Uses the same
  # MOB_MLX_LOCAL_TARBALL_DIR override the MLXDownloader tests use so
  # ensure_ios_device/0 doesn't touch the network.
  defp stage_mlx_cache(tmp, opts) do
    bundle_name = MobDev.MLXDownloader.name(:ios_device)
    tarball_name = MobDev.MLXDownloader.tarball_name(:ios_device)

    # Build the staging dir (what the tarball will contain).
    stage_root = Path.join(tmp, "stage")
    bundle_dir = Path.join(stage_root, bundle_name)
    File.mkdir_p!(Path.join(bundle_dir, "lib"))
    File.mkdir_p!(Path.join([bundle_dir, "include", "mlx"]))
    File.write!(Path.join([bundle_dir, "lib", "libmlx.a"]), "stub-mlx")
    File.write!(Path.join([bundle_dir, "lib", "libemlx.a"]), "stub-emlx")
    File.write!(Path.join(bundle_dir, "VERSION"), "mlx_version=stub\nvariant=test\n")

    if opts[:with_metallib] do
      File.write!(Path.join([bundle_dir, "lib", "mlx.metallib"]), "stub-metallib-bytes")
    end

    # Pack into a tarball at the location the local-tarball override
    # expects.
    local_dir = Path.join(tmp, "local")
    File.mkdir_p!(local_dir)
    tar_out = Path.join(local_dir, tarball_name)

    {_, 0} = System.cmd("tar", ["-czf", tar_out, "-C", stage_root, bundle_name])
    File.rm_rf!(stage_root)

    # Point the downloader at a fresh tmp cache + the staged tarball.
    cache_dir = Path.join(tmp, "cache")
    System.put_env("MOB_CACHE_DIR", cache_dir)
    System.put_env("MOB_MLX_LOCAL_TARBALL_DIR", local_dir)
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  # ── Pin script + patch presence ──────────────────────────────────────────
  # The Metal build process depends on two files living at known paths.
  # If a refactor removes or renames either, fail loudly here instead of
  # silently producing a CPU-only bundle.

  describe "MLX Metal build artifacts present" do
    test "ios_device_metal.sh exists and is executable" do
      script =
        Path.join([
          File.cwd!(),
          "scripts/release/mlx/ios_device_metal.sh"
        ])

      assert File.regular?(script), "expected #{script} to exist"

      assert File.stat!(script).mode |> Bitwise.band(0o111) > 0,
             "expected #{script} to be executable"
    end

    # ExSlop flags this as "doesn't exercise application code" — strictly true
    # (it only touches File.regular?/1 + String.contains?/2) but the assertion
    # is on a build asset the deploy pipeline consumes. Losing the patch
    # silently would break iOS Metal builds in a way a regular test couldn't
    # catch, since the consumer is `mix mob.deploy --native --ios`, not BEAM.
    # credo:disable-for-next-line Jump.CredoChecks.VacuousTest
    test "iOS-Metal CMake patch file exists" do
      patch =
        Path.join([
          File.cwd!(),
          "scripts/release/mlx/patches/0001-ios-metal-build.patch"
        ])

      assert File.regular?(patch), "expected #{patch} to exist"

      content = File.read!(patch)
      assert String.contains?(content, "iOS"), "patch should mention iOS"
      assert String.contains?(content, "iphoneos"), "patch should switch to iphoneos SDK"
    end
  end

  describe "__regen_formats__/2 (driver_tab format selection)" do
    test "an app with existing tables keeps its format(s)" do
      assert NativeBuild.__regen_formats__([:zig], false) == [:zig]
      assert NativeBuild.__regen_formats__([:c], true) == [:c]
      assert NativeBuild.__regen_formats__([:zig, :c], false) == [:zig, :c]
    end

    test "no existing table + no plugin NIFs → generate nothing (links against mob core)" do
      assert NativeBuild.__regen_formats__([], false) == []
    end

    test "no existing table + a plugin NIF → create a zig table (the device fix)" do
      # Without this, a plugin's <module>_nif_init links but never registers,
      # so the NIF is :nif_not_loaded on device (caught verifying the showcase).
      assert NativeBuild.__regen_formats__([], true) == [:zig]
    end
  end

  describe "__prune_plugin_artifacts__/2 (the plugin-removal prune)" do
    setup do
      dir = Path.join(System.tmp_dir!(), "mob_prune_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      cwd = File.cwd!()
      File.cd!(dir)
      on_exit(fn -> File.cd!(cwd) end)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    defp touch!(rel) do
      File.mkdir_p!(Path.dirname(rel))
      File.write!(rel, "x")
      rel
    end

    test "first run prunes nothing and records the current set" do
      a = touch!("android/app/src/main/java/io/cam/CamBridge.kt")
      assert NativeBuild.__prune_plugin_artifacts__(:android_kotlin, [a]) == []
      assert File.exists?(a)
      assert File.exists?("priv/generated/.mob_plugin_artifacts/android_kotlin")
    end

    test "a file dropped from the current set is deleted on the next run" do
      cam = touch!("android/app/src/main/java/io/cam/CamBridge.kt")
      loc = touch!("android/app/src/main/java/io/loc/LocBridge.kt")
      NativeBuild.__prune_plugin_artifacts__(:android_kotlin, [cam, loc])

      # mob_camera removed: next build only writes the location bridge.
      pruned = NativeBuild.__prune_plugin_artifacts__(:android_kotlin, [loc])

      assert pruned == [cam]
      refute File.exists?(cam), "orphaned bridge should be pruned"
      assert File.exists?(loc), "still-activated bridge must survive"
    end

    test "an empty current set (all plugins removed) prunes everything prior" do
      a = touch!("priv/generated/plugin_assets/assets/plugin/cam/icon.png")
      NativeBuild.__prune_plugin_artifacts__(:images, [a])

      assert NativeBuild.__prune_plugin_artifacts__(:images, []) == [a]
      refute File.exists?(a)
    end

    test "scopes are independent — pruning one never touches another" do
      kt = touch!("android/app/src/main/java/io/cam/CamBridge.kt")
      mig = touch!("priv/repo/migrations/20260101_cam.exs")
      NativeBuild.__prune_plugin_artifacts__(:android_kotlin, [kt])
      NativeBuild.__prune_plugin_artifacts__(:migrations, [mig])

      # Re-run kotlin with nothing; the migration in another scope is untouched.
      NativeBuild.__prune_plugin_artifacts__(:android_kotlin, [])

      refute File.exists?(kt)
      assert File.exists?(mig)
    end

    test "a ledgered path already gone (manually deleted) does not crash" do
      a = touch!("android/app/src/main/java/io/cam/CamBridge.kt")
      NativeBuild.__prune_plugin_artifacts__(:android_kotlin, [a])
      File.rm!(a)

      assert NativeBuild.__prune_plugin_artifacts__(:android_kotlin, []) == []
    end
  end

  describe "zig_build_plan/3 (fail fast when the JNI build can't succeed)" do
    test "no build.zig: nothing to do, regardless of zig or C sources" do
      assert NativeBuild.zig_build_plan(false, :missing, false) == :skip_no_build_zig

      exact = {:ok, MobDev.Toolchain.required_zig_version()}
      assert NativeBuild.zig_build_plan(false, exact, true) == :skip_no_build_zig

      assert NativeBuild.zig_build_plan(false, {:version_mismatch, "old"}, true) ==
               :skip_no_build_zig
    end

    test "exact Zig present: drive the real build.zig path" do
      exact = {:ok, MobDev.Toolchain.required_zig_version()}
      assert NativeBuild.zig_build_plan(true, exact, false) == :run_zig
    end

    test "no zig but the mob dep still ships C sources: CMake fallback can compile them" do
      assert NativeBuild.zig_build_plan(true, :missing, true) == :legacy_cmake
    end

    test "no zig AND no C sources (mob 0.7+): obvious failure, so signal :zig_required" do
      assert NativeBuild.zig_build_plan(true, :missing, false) == {:zig_required, :missing}
    end

    test "wrong or broken Zig fails even when legacy C sources exist" do
      mismatch = {:version_mismatch, "0.15.2"}
      failed = {:version_command_failed, "dyld failure", 127}

      assert NativeBuild.zig_build_plan(true, mismatch, true) == {:zig_required, mismatch}
      assert NativeBuild.zig_build_plan(true, failed, true) == {:zig_required, failed}
    end
  end

  describe "zig_required_message/0" do
    test "names the cause and the exact fix" do
      msg = NativeBuild.zig_required_message()

      # the cause: zig missing + the vanished C fallback source
      assert msg =~ "zig is not on your PATH"
      assert msg =~ "mob_nif.c"
      # the fix: the exact application-build version, plus how to verify
      assert msg =~ MobDev.Toolchain.required_zig_version()
      refute msg =~ "zig 0.15"
      refute msg =~ "ziglang.org/download"
      assert msg =~ "mix mob.doctor"
    end

    test "reports an installed version mismatch" do
      msg = NativeBuild.zig_required_message({:version_mismatch, "0.15.2"})

      assert msg =~ "found 0.15.2"
      assert msg =~ MobDev.Toolchain.required_zig_version()
    end

    test "reports a failed version command" do
      msg = NativeBuild.zig_required_message({:version_command_failed, "dyld failure", 127})

      assert msg =~ "exited 127"
      assert msg =~ "dyld failure"
    end

    test "stays in plain prose (no em dashes leaking into user-facing output)" do
      refute NativeBuild.zig_required_message() =~ "—"
    end
  end

  describe "install_outcome/2 (in-place install -r, clean reinstall, or stop)" do
    test ":ok on a successful in-place reinstall — app data is preserved" do
      assert NativeBuild.install_outcome("Performing Streamed Install\nSuccess\n", 0) == :ok
    end

    test "clean reinstall on signature mismatch (INSTALL_FAILED_UPDATE_INCOMPATIBLE)" do
      out =
        "adb: failed to install app.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: " <>
          "Existing package com.x signatures do not match newer version; ignoring!]"

      assert NativeBuild.install_outcome(out, 1) ==
               {:clean_reinstall, "INSTALL_FAILED_UPDATE_INCOMPATIBLE"}
    end

    test "clean reinstall on version downgrade (INSTALL_FAILED_VERSION_DOWNGRADE)" do
      assert NativeBuild.install_outcome("Failure [INSTALL_FAILED_VERSION_DOWNGRADE]", 1) ==
               {:clean_reinstall, "INSTALL_FAILED_VERSION_DOWNGRADE"}
    end

    test "no uninstall when the device is out of storage: the reason and a hint" do
      out = "adb: failed to install app.apk: Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]"

      assert NativeBuild.install_outcome(out, 1) ==
               {:failed, "INSTALL_FAILED_INSUFFICIENT_STORAGE"}

      assert NativeBuild.install_failure_hint("INSTALL_FAILED_INSUFFICIENT_STORAGE") =~
               "out of storage"
    end

    test "no uninstall on any other INSTALL_FAILED code, even with exit 0" do
      assert NativeBuild.install_outcome("Failure [INSTALL_FAILED_INVALID_APK]", 0) ==
               {:failed, "INSTALL_FAILED_INVALID_APK"}
    end

    test "no uninstall when adb itself fails; the reason is adb's last line" do
      assert NativeBuild.install_outcome("* daemon started\nerror: device offline\n", 1) ==
               {:failed, "error: device offline"}

      assert NativeBuild.install_outcome("", 1) == {:failed, "adb exit 1"}
    end
  end

  describe "plist_array_additions/2 (plugin array plist merge, e.g. UIBackgroundModes)" do
    test "returns items not already present, input order preserved" do
      assert NativeBuild.plist_array_additions(
               ["audio"],
               ["bluetooth-central", "bluetooth-peripheral"]
             ) == ["bluetooth-central", "bluetooth-peripheral"]
    end

    test "skips items already on disk (idempotent re-merge)" do
      assert NativeBuild.plist_array_additions(
               ["audio", "bluetooth-central"],
               ["bluetooth-central", "bluetooth-peripheral"]
             ) == ["bluetooth-peripheral"]
    end

    test "de-duplicates within the requested items" do
      assert NativeBuild.plist_array_additions([], ["x", "x", "y"]) == ["x", "y"]
    end

    test "drops non-binary entries" do
      assert NativeBuild.plist_array_additions([], ["ok", :atom, 1, nil]) == ["ok"]
    end

    test "empty when everything is already present" do
      assert NativeBuild.plist_array_additions(["a", "b"], ["a", "b"]) == []
    end
  end

  describe "build_file_supports_plugins?/1 (MOB-7: blank-iOS mob_register_plugins link)" do
    test "true when the iOS build file exposes the plugin_swift_files option" do
      src = ~s|
        const plugin_swift_files = b.option([]const u8, "plugin_swift_files", "…") orelse "";
        const plugin_frameworks = b.option([]const u8, "plugin_frameworks", "…") orelse "";
      |

      assert NativeBuild.build_file_supports_plugins?(src)
    end

    test "false for a pre-plugin build file (no plugin_swift_files option)" do
      src = ~s|
        const mob_dir = b.option([]const u8, "mob_dir", "…") orelse "";
        const sdkroot = b.option([]const u8, "sdkroot", "…") orelse "";
      |

      refute NativeBuild.build_file_supports_plugins?(src)
    end

    test "false for empty content" do
      refute NativeBuild.build_file_supports_plugins?("")
    end
  end

  describe "ios_plugin_swift_mode/2 (MOB-7: the actual bootstrap decision)" do
    # This is the fix. The :bootstrap_only case — no plugins activated, but the
    # build file supports plugins (so its AppDelegate calls mob_register_plugins)
    # — is what a --blank iOS app needs; flipping it back to :none reintroduces
    # the undefined-symbol link failure.
    test "no plugins + plugin-aware build file => :bootstrap_only (the MOB-7 fix)" do
      assert NativeBuild.ios_plugin_swift_mode([], true) == :bootstrap_only
    end

    test "no plugins + legacy build file => :none (omit flags, keep legacy building)" do
      assert NativeBuild.ios_plugin_swift_mode([], false) == :none
    end

    test "activated plugins => :with_plugins regardless of build-file support" do
      assert NativeBuild.ios_plugin_swift_mode([{"dir", %{}}], true) == :with_plugins
      assert NativeBuild.ios_plugin_swift_mode([{"dir", %{}}], false) == :with_plugins
    end
  end

  describe "ios_build_file_supports_plugins?/1 (file-read wrapper)" do
    @describetag :tmp_dir

    test "true when the file exists and declares the option", %{tmp_dir: dir} do
      path = Path.join(dir, "build.zig")
      File.write!(path, ~s|const plugin_swift_files = b.option(...);|)
      assert NativeBuild.ios_build_file_supports_plugins?(path)
    end

    test "false when the file exists without the option", %{tmp_dir: dir} do
      path = Path.join(dir, "build.zig")
      File.write!(path, ~s|const mob_dir = b.option(...);|)
      refute NativeBuild.ios_build_file_supports_plugins?(path)
    end

    test "false when the file is missing (legacy scaffold, no build.zig)", %{tmp_dir: dir} do
      refute NativeBuild.ios_build_file_supports_plugins?(Path.join(dir, "does_not_exist.zig"))
    end
  end

  describe "remove_stale_release_otp_zip/1" do
    @describetag :tmp_dir

    # Regression guard: `mix mob.release --android` used to write
    # `assets/otp.zip` into the shared `src/main/assets/` source set, which
    # Gradle merges into every build variant. A checkout that had ever run a
    # release build carried that file into every subsequent debug build too,
    # where MobBridge.kt's extractOtpIfNeeded() would re-extract it on the
    # next app launch and silently overwrite freshly pushed dev BEAMs with
    # the stale release snapshot. Release builds now write to the
    # variant-scoped `src/release/assets/` instead, but existing checkouts
    # may still carry the leftover file — the debug build path removes it
    # so it can't keep poisoning deploys.
    test "removes a leftover otp.zip from the shared main asset source set", %{tmp_dir: dir} do
      assets_dir = Path.join([dir, "app", "src", "main", "assets"])
      File.mkdir_p!(assets_dir)
      stale = Path.join(assets_dir, "otp.zip")
      File.write!(stale, "stale release bundle")

      assert NativeBuild.remove_stale_release_otp_zip(dir) == :ok
      refute File.exists?(stale)
    end

    test "is a no-op when no stale zip is present", %{tmp_dir: dir} do
      assert NativeBuild.remove_stale_release_otp_zip(dir) == :ok
    end

    test "leaves sibling assets (e.g. logos) untouched", %{tmp_dir: dir} do
      assets_dir = Path.join([dir, "app", "src", "main", "assets"])
      File.mkdir_p!(assets_dir)
      File.write!(Path.join(assets_dir, "otp.zip"), "stale")
      logo = Path.join(assets_dir, "mob_logo_dark.png")
      File.write!(logo, "logo bytes")

      NativeBuild.remove_stale_release_otp_zip(dir)

      assert File.exists?(logo)
    end
  end

  describe "gradle_assemble/1" do
    @describetag :tmp_dir

    # MOB-469: Gradle's locks are OS-held; unlinking a lock file lets a
    # concurrent build take a fresh lock and write the shared caches at once.
    test "leaves Gradle's lock files in GRADLE_USER_HOME alone", %{tmp_dir: dir} do
      home = Path.join(dir, "gradle_home")
      android = Path.join(dir, "android")
      File.mkdir_p!(android)
      File.write!(Path.join(android, "gradlew"), "exit 0\n")

      locks =
        for rel <- [
              "native/68d5/linux-amd64/libnative-platform.so.lock",
              "daemon/8.2.1/registry.bin.lock",
              "wrapper/dists/gradle-8.2.1-bin/abc/gradle-8.2.1-bin.zip.lck",
              "caches/8.2.1/fileHashes/fileHashes.lock",
              "caches/journal-1/journal-1.lock",
              "caches/transforms-3/abc/results.bin.lck"
            ] do
          path = Path.join(home, rel)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "")
          path
        end

      prev = System.get_env("GRADLE_USER_HOME")
      System.put_env("GRADLE_USER_HOME", home)

      on_exit(fn ->
        if prev,
          do: System.put_env("GRADLE_USER_HOME", prev),
          else: System.delete_env("GRADLE_USER_HOME")
      end)

      ExUnit.CaptureIO.capture_io(fn ->
        assert NativeBuild.gradle_assemble(android) == :ok
      end)

      for lock <- locks, do: assert(File.exists?(lock), lock)
    end
  end

  # ── ios_bundle_id/1 ───────────────────────────────────────────────────────────
  #
  # The sim bundle, the device bundle, and code signing must all stamp the
  # same id. They used to disagree: the sim path never touched
  # CFBundleIdentifier (so the sim app kept ios/Info.plist's value) while the
  # device path stamped this one, and `MobDev.Deployer` addressed a third.

  describe "ios_bundle_id/1" do
    test ":ios_bundle_id overrides :bundle_id" do
      cfg = [bundle_id: "com.example.mishka_mob", ios_bundle_id: "com.genericjam.mishkamob"]
      assert NativeBuild.ios_bundle_id(cfg) == "com.genericjam.mishkamob"
    end

    test "falls back to :bundle_id when :ios_bundle_id is absent" do
      assert NativeBuild.ios_bundle_id(bundle_id: "com.example.shared") ==
               "com.example.shared"
    end

    test "an underscored Android applicationId does not leak into the iOS id" do
      # Apple rejects `_` in a bundle id, so a project whose Android
      # applicationId has one must set :ios_bundle_id — the case that
      # surfaced the bug.
      cfg = [bundle_id: "com.example.mishka_mob", ios_bundle_id: "com.genericjam.mishkamob"]
      refute NativeBuild.ios_bundle_id(cfg) =~ "_"
    end

    test "nil when neither key is set — load_config/0 always supplies :bundle_id" do
      assert NativeBuild.ios_bundle_id([]) == nil
    end
  end

  describe "build_outcome/2 — MOB-150" do
    # The observed bug: `mix mob.deploy --android --native` with no `sdk.dir`
    # in android/local.properties printed a skip warning, built nothing, and
    # exited 0. The old rule was `ok_count == length(results)`, which is
    # `0 == 0` for a run that produced no results at all.

    test "everything asked for was built" do
      assert NativeBuild.build_outcome([{:ok, "Android"}], [:android]) == :ok
    end

    test "a build that failed is a failure" do
      results = [{:error, "Android", "gradle exited 1"}]
      assert {:error, message} = NativeBuild.build_outcome(results, [:android])
      assert message =~ "1 native build(s) failed"
    end

    test "building nothing when nothing was asked for is fine" do
      # A default `mix mob.deploy --native` on a machine with only the iOS
      # toolchain: Android is skipped and nobody asked for it.
      assert NativeBuild.build_outcome([], []) == :ok
      assert NativeBuild.build_outcome([{:ok, "iOS"}], []) == :ok
    end

    test "building nothing for a platform you named is a failure" do
      assert {:error, message} = NativeBuild.build_outcome([], [:android])
      assert message =~ "nothing was built for --android"
    end

    test "building only the other platform you named is a failure" do
      # `--android --ios` where the Android toolchain is missing: iOS
      # succeeding must not mask the half that was skipped.
      assert {:error, message} =
               NativeBuild.build_outcome([{:ok, "iOS"}], [:android, :ios])

      assert message =~ "--android"
      refute message =~ "--ios"
    end

    test "the device iOS label counts as iOS" do
      # The physical-device chain reports "iOS (device)", not "iOS", and a
      # prefix match is what keeps that from reading as an unserved request.
      assert NativeBuild.build_outcome([{:ok, "iOS (device)"}], [:ios]) == :ok
    end

    test "a failure outranks an unserved request" do
      results = [{:error, "iOS", "zig exited 2"}]
      assert {:error, message} = NativeBuild.build_outcome(results, [:android, :ios])
      assert message =~ "failed"
    end
  end

  describe "with_temp_build_dir/2 (MOB-313: iOS builds leaked their build dir)" do
    # A private TMPDIR, so "nothing is left behind" means the sandbox is empty
    # rather than "no dir with this name", which other builds can't disturb.
    setup do
      sandbox =
        Path.join(System.tmp_dir!(), "mob313_tmpdir_#{System.unique_integer([:positive])}")

      File.mkdir_p!(sandbox)
      previous = System.get_env("TMPDIR")
      System.put_env("TMPDIR", sandbox)

      on_exit(fn ->
        if previous, do: System.put_env("TMPDIR", previous), else: System.delete_env("TMPDIR")
        File.rm_rf!(sandbox)
      end)

      %{sandbox: sandbox}
    end

    # What a device build leaves in its dir: the binary, a bundled .app with
    # nested runtime files, and codesign scratch.
    defp fill_like_a_device_build(dir) do
      app = Path.join(dir, "Demo.app")
      File.mkdir_p!(Path.join(app, "otp/lib/kernel/ebin"))
      File.write!(Path.join(app, "otp/lib/kernel/ebin/kernel.beam"), "beam")
      File.write!(Path.join(dir, "Demo"), "mach-o")
      File.write!(Path.join(dir, "mob_device.entitlements"), "<plist/>")
    end

    test "hands the function an empty dir under TMPDIR and removes it after success", %{
      sandbox: sandbox
    } do
      result =
        NativeBuild.with_temp_build_dir("ios_device", fn dir ->
          assert Path.dirname(dir) == sandbox
          assert Path.basename(dir) =~ ~r/^mob_ios_device_\d+_\d+$/
          assert File.ls!(dir) == []
          fill_like_a_device_build(dir)
          {:ok, "iOS (device)"}
        end)

      assert result == {:ok, "iOS (device)"}
      assert File.ls!(sandbox) == []
    end

    test "removes the dir when the build returns an error", %{sandbox: sandbox} do
      result =
        NativeBuild.with_temp_build_dir("ios_device", fn dir ->
          fill_like_a_device_build(dir)
          {:error, "iOS", "devicectl install failed"}
        end)

      assert result == {:error, "iOS", "devicectl install failed"}
      assert File.ls!(sandbox) == []
    end

    test "removes the dir and re-raises when a build step raises", %{sandbox: sandbox} do
      assert_raise File.CopyError, fn ->
        NativeBuild.with_temp_build_dir("ios_device", fn dir ->
          fill_like_a_device_build(dir)
          # The bundle steps copy with File.cp!/2, which raises.
          File.cp!(Path.join(dir, "no_such_binary"), Path.join(dir, "Demo.app/Demo"))
        end)
      end

      assert File.ls!(sandbox) == []
    end

    test "removes the dir when a build step throws", %{sandbox: sandbox} do
      # bundle_ios_device_app/4 throws when bundle_id is unset.
      assert catch_throw(
               NativeBuild.with_temp_build_dir("ios_device", fn dir ->
                 fill_like_a_device_build(dir)
                 throw({:error, "bundle_id not set in mob.exs"})
               end)
             ) == {:error, "bundle_id not set in mob.exs"}

      assert File.ls!(sandbox) == []
    end

    test "two builds at once get separate dirs", %{sandbox: sandbox} do
      # Two devices of one project deploying concurrently must not share (and
      # then delete) each other's bundle.
      NativeBuild.with_temp_build_dir("ios_device", fn outer ->
        NativeBuild.with_temp_build_dir("ios_device", fn inner ->
          refute inner == outer
        end)

        assert File.dir?(outer), "the inner build removed the outer build's dir"
      end)

      assert File.ls!(sandbox) == []
    end

    test "names the dir after the OS process, so deploys from separate VMs can't collide" do
      # unique_integer restarts low in every VM (a real sim build got
      # `mob_ios_sim_2`), so two `mix mob.deploy` runs would otherwise share a
      # name and the first to finish would delete the other's bundle.
      NativeBuild.with_temp_build_dir("ios_device", fn dir ->
        assert String.starts_with?(Path.basename(dir), "mob_ios_device_#{:os.getpid()}_")
      end)
    end
  end

  describe "ios_build_inputs_dir/1 (MOB-313: zig's cache keys on source paths)" do
    setup do
      root = Path.join(Mix.Project.build_path(), "mob_ios")
      existed? = File.exists?(root)
      on_exit(fn -> unless existed?, do: File.rm_rf!(root) end)
    end

    test "is the same project-local dir on every build, one per target" do
      sim = NativeBuild.ios_build_inputs_dir(:ios_sim)
      device = NativeBuild.ios_build_inputs_dir(:ios_device)

      assert File.dir?(sim) and File.dir?(device)
      assert NativeBuild.ios_build_inputs_dir(:ios_sim) == sim
      refute sim == device
      assert String.starts_with?(sim, Mix.Project.build_path() <> "/")
    end
  end

  describe "write_build_input!/2" do
    @describetag :tmp_dir

    test "writes a new file and leaves no temp file behind", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "enif_keepalive.c")

      assert :ok = NativeBuild.write_build_input!(path, ["/* a */\n", "int x;\n"])
      assert File.read!(path) == "/* a */\nint x;\n"
      assert File.ls!(tmp_dir) == ["enif_keepalive.c"]
    end

    test "leaves a file that already has the content untouched", %{tmp_dir: tmp_dir} do
      # Every build regenerates the same sources; rewriting them would race a
      # concurrent build of the same project reading them.
      path = Path.join(tmp_dir, "mob_plugin_bootstrap.swift")
      File.write!(path, "func mob_register_plugins() {}\n")
      old = {{2020, 1, 1}, {0, 0, 0}}
      File.touch!(path, old)

      :ok = NativeBuild.write_build_input!(path, "func mob_register_plugins() {}\n")

      assert File.stat!(path, time: :universal).mtime == old
    end

    test "replaces a file whose content changed", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "mob_plugin_bootstrap.swift")
      File.write!(path, "old\n")

      :ok = NativeBuild.write_build_input!(path, "new\n")

      assert File.read!(path) == "new\n"
      assert File.ls!(tmp_dir) == ["mob_plugin_bootstrap.swift"]
    end
  end

  describe "collect_all_fonts/0 in a host project with an activated style" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "mob_style_fonts_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(tmp) end)
      suffix = System.unique_integer([:positive])
      host = Path.join(tmp, "host")
      style = Path.join(tmp, "elsewhere/sfonts")

      for {dir, rel} <- [{host, "priv/fonts/App.ttf"}, {style, "priv/fonts/Style-Medium.ttf"}] do
        File.mkdir_p!(Path.join(dir, "priv/fonts"))
        File.write!(Path.join(dir, rel), "font")
      end

      File.write!(Path.join(style, "mix.exs"), """
      defmodule SFonts#{suffix}.MixProject do
        use Mix.Project
        def project, do: [app: :sfonts, version: "0.1.0"]
      end
      """)

      File.write!(Path.join(host, "mix.exs"), """
      defmodule SFontsHost#{suffix}.MixProject do
        use Mix.Project
        def project, do: [app: :host, version: "0.1.0", deps: [{:sfonts, path: "../elsewhere/sfonts"}]]
      end
      """)

      File.write!(Path.join(host, "mob.exs"), """
      import Config
      config :mob, styles: [:sfonts], default_style: :sfonts
      """)

      write_style_manifest = fn fonts ->
        File.write!(
          Path.join(style, "priv/mob_style.exs"),
          inspect(%{
            name: :sfonts,
            mob_version: "~> 0.9",
            style_spec_version: 1,
            theme: SFonts.Theme,
            assets: %{fonts: fonts}
          })
        )
      end

      # on_clean_slate makes the fixture the top-level project (see the
      # classify_project_nif path-dep test above).
      collect = fn ->
        Mix.ProjectStack.on_clean_slate(fn ->
          Mix.Project.in_project(:"sfonts_host#{suffix}", host, fn _ ->
            NativeBuild.collect_all_fonts()
          end)
        end)
      end

      {:ok, write_style_manifest: write_style_manifest, collect: collect}
    end

    test "the style's fonts join the app's", %{write_style_manifest: write, collect: collect} do
      write.(["priv/fonts/Style-Medium.ttf"])

      assert [app, style_font] = collect.()
      assert app == "priv/fonts/App.ttf"
      # deps_paths resolves symlinks (macOS /var → /private/var).
      assert String.ends_with?(style_font, "elsewhere/sfonts/priv/fonts/Style-Medium.ttf")
      assert Path.type(style_font) == :absolute
    end

    test "a style font that doesn't exist fails the build", %{
      write_style_manifest: write,
      collect: collect
    } do
      write.(["priv/fonts/Gone.ttf"])

      assert_raise ArgumentError, ~r/style :sfonts declares font "priv\/fonts\/Gone.ttf"/, collect
    end
  end

  # MOB-493: a path/override mob older than 0.9.25 hard-codes erts-17.0 and
  # would build fine, then die at boot on the erts-17.1.1 runtime.
  describe "mob_finds_erts/1" do
    @tag :tmp_dir
    test "accepts a mob that finds the ERTS dir at runtime, rejects one that doesn't",
         %{tmp_dir: mob_dir} do
      assert {:error, message} = NativeBuild.mob_finds_erts(mob_dir)
      assert message =~ "older than 0.9.25"

      for rel <- ["android/jni/mob_erts_dir.zig", "ios/mob_erts_dir.h"] do
        File.mkdir_p!(Path.dirname(Path.join(mob_dir, rel)))
        File.write!(Path.join(mob_dir, rel), "")
      end

      assert NativeBuild.mob_finds_erts(mob_dir) == :ok
    end

    @tag :tmp_dir
    test "the Android and iOS-simulator builds stop on such a mob before fetching a runtime",
         %{tmp_dir: mob_dir} do
      ExUnit.CaptureIO.capture_io(fn ->
        assert {:error, android} =
                 NativeBuild.build_android_native([mob_dir: mob_dir], abis: ["arm64-v8a"])

        assert android =~ "older than 0.9.25"

        assert {:error, "iOS", ios} =
                 NativeBuild.build_ios([mob_dir: mob_dir, elixir_lib: mob_dir], [])

        assert ios =~ "older than 0.9.25"
      end)
    end
  end
end
