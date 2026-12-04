defmodule MobDev.HotPushMobExsTest do
  # File.cd!/2 changes the cwd of the whole VM.
  use ExUnit.Case, async: false

  alias MobDev.{HotPush, NativeBuild, OtpRequiredApps}
  alias MobDev.Plugin.NifActivation

  @moduletag :tmp_dir

  # Mix.Project.build_path/0 is relative to the cwd: keep it on mob_dev's own
  # _build inside File.cd!/2, so the closures are real.
  setup do
    previous = System.get_env("MIX_BUILD_PATH")
    System.put_env("MIX_BUILD_PATH", Mix.Project.build_path())

    on_exit(fn ->
      if previous,
        do: System.put_env("MIX_BUILD_PATH", previous),
        else: System.delete_env("MIX_BUILD_PATH")
    end)
  end

  test "Android release target reads exclude_optional_apps from mob.exs", %{tmp_dir: dir} do
    mob_exs = Path.join(dir, "mob.exs")
    File.write!(mob_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: [:ignitor]\n")

    File.cd!(dir, fn ->
      out =
        ExUnit.CaptureIO.capture_io(fn ->
          HotPush.runtime_lib_names(target: :android_release)
        end)

      assert out =~ "ignitor is not an optional dependency of any shipped app"
    end)
  end

  test "dev deploy, push and snapshot callers ignore exclude_optional_apps and warn once", %{
    tmp_dir: dir
  } do
    project = setup_optional_nif_project(Path.join(dir, "dev_callers"), false)

    Mix.ProjectStack.on_clean_slate(fn ->
      Mix.Project.in_project(:nif_scope_opt, project, fn _ ->
        System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))

        out =
          ExUnit.CaptureIO.capture_io(fn ->
            assert MapSet.member?(HotPush.runtime_lib_names(), "opt_nif_plugin")

            dirs = HotPush.runtime_beam_dirs()
            assert Enum.any?(dirs, &String.ends_with?(&1, "/opt_nif_plugin/ebin"))

            snap = HotPush.snapshot_beams()

            assert Enum.any?(
                     Map.keys(snap),
                     &String.ends_with?(&1, "/opt_nif_plugin/ebin/Elixir.OptNifPlugin.beam")
                   )
          end)

        assert [line] = String.split(out, "\n", trim: true)
        assert line =~ "exclude_optional_apps only applies to Android release builds"
      end)
    end)
  end

  test "the Android release bakes Insider's environment as production; a dev push doesn't", %{
    tmp_dir: dir
  } do
    project = setup_optional_nif_project(Path.join(dir, "insider_release"), false)
    File.mkdir_p!(Path.join(project, "config"))

    # Unconditional: this runs in MIX_ENV=test, where a generated app's
    # `config_env() == :dev` branch would not apply.
    File.write!(Path.join(project, "config/config.exs"), """
    import Config
    config :insider, :environment, :development
    """)

    Mix.ProjectStack.on_clean_slate(fn ->
      Mix.Project.in_project(:nif_scope_opt, project, fn _ ->
        System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/dev"))
        beam = Path.join(Mix.Project.compile_path(), "mob_app_config.beam")

        ExUnit.CaptureIO.capture_io(fn -> HotPush.runtime_beam_dirs(target: :android_release) end)
        assert baked_insider_env(beam) == :production

        ExUnit.CaptureIO.capture_io(fn -> HotPush.runtime_beam_dirs() end)
        assert baked_insider_env(beam) == :development
      end)
    end)
  end

  defp baked_insider_env(beam_path) do
    {:module, mod} =
      :code.load_binary(:mob_app_config, ~c"mob_app_config.beam", File.read!(beam_path))

    # apply/3: the module doesn't exist when this file compiles.
    apply(mod, :config, [])[:insider][:environment]
  after
    :code.purge(:mob_app_config)
    :code.delete(:mob_app_config)
    :code.purge(:mob_app_config)
  end

  test "imported mob.local.exs add, edit and removal take effect in the same process", %{
    tmp_dir: dir
  } do
    project = setup_optional_nif_project(Path.join(dir, "fresh_config"), false)
    mob_exs = Path.join(project, "mob.exs")
    local_exs = Path.join(project, "mob.local.exs")

    File.write!(mob_exs, """
    import Config
    if File.exists?(Path.join(__DIR__, "mob.local.exs")), do: import_config("mob.local.exs")
    """)

    Mix.ProjectStack.on_clean_slate(fn ->
      Mix.Project.in_project(:nif_scope_opt, project, fn _ ->
        System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))

        assert MapSet.member?(
                 HotPush.runtime_lib_names(target: :android_release),
                 "opt_nif_plugin"
               )

        File.write!(
          local_exs,
          "import Config\nconfig :mob_dev, exclude_optional_apps: [:opt_nif_plugin]\n"
        )

        ExUnit.CaptureIO.capture_io(fn ->
          refute MapSet.member?(
                   HotPush.runtime_lib_names(target: :android_release),
                   "opt_nif_plugin"
                 )
        end)

        File.write!(local_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: []\n")

        assert MapSet.member?(
                 HotPush.runtime_lib_names(target: :android_release),
                 "opt_nif_plugin"
               )

        File.write!(
          local_exs,
          "import Config\nconfig :mob_dev, exclude_optional_apps: [:opt_nif_plugin]\n"
        )

        File.rm!(local_exs)

        assert MapSet.member?(
                 HotPush.runtime_lib_names(target: :android_release),
                 "opt_nif_plugin"
               )
      end)
    end)
  end

  describe "OtpRequiredApps.for_project/2" do
    # mint lists castore in optional_applications; excluded in mob.exs.
    setup %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "mob.exs"),
        "import Config\nconfig :mob_dev, exclude_optional_apps: [:castore]\n"
      )

      otp = Path.join(dir, "otp")
      File.mkdir_p!(Path.join(otp, "lib"))
      %{otp: otp}
    end

    test ":dev, :ios and :ios_release keep excluded apps and warn once", %{
      tmp_dir: dir,
      otp: otp
    } do
      File.cd!(dir, fn ->
        out =
          ExUnit.CaptureIO.capture_io(fn ->
            assert MapSet.member?(OtpRequiredApps.for_project(otp, :dev), "castore")
            assert MapSet.member?(OtpRequiredApps.for_project(otp, :ios), "castore")
            assert MapSet.member?(OtpRequiredApps.for_project(otp, :ios_release), "castore")
          end)

        assert [line] = String.split(out, "\n", trim: true)
        assert line =~ "exclude_optional_apps only applies to Android release builds"
      end)
    end

    test ":android_release applies exclude_optional_apps", %{tmp_dir: dir, otp: otp} do
      File.cd!(dir, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          refute MapSet.member?(OtpRequiredApps.for_project(otp, :android_release), "castore")
        end)
      end)
    end
  end

  describe "iOS slimming consumers" do
    test "physical-device slim keeps an optional OTP app despite the Android-only key", %{
      tmp_dir: dir
    } do
      project = setup_optional_otp_project(Path.join(dir, "ios_device"), :ios_device_scope)
      app_path = Path.join(project, "Device.app")
      inets = write_otp_app(Path.join(app_path, "otp"), "inets", "9.8.1", [:kernel])
      previous_slim = System.get_env("MOB_SLIM")
      System.put_env("MOB_SLIM", "1")

      try do
        Mix.ProjectStack.on_clean_slate(fn ->
          Mix.Project.in_project(:ios_device_scope, project, fn _ ->
            System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))

            ExUnit.CaptureIO.capture_io(fn ->
              assert :ok = NativeBuild.slim_ios_device_bundle(app_path, [])
            end)
          end)
        end)
      after
        restore_env("MOB_SLIM", previous_slim)
      end

      assert File.dir?(inets)
    end

    @tag :macos_only
    test "iOS release passes its unexcluded closure to the generated release script", %{
      tmp_dir: dir
    } do
      project = setup_optional_otp_project(Path.join(dir, "ios_release"), :ios_release_scope)
      capture = Path.join(dir, "release_keep_libs")
      tools = Path.join(dir, "tools")
      cache = Path.join(dir, "cache")
      previous_path = System.get_env("PATH")
      previous_cache = System.get_env("MOB_CACHE_DIR")
      previous_capture = System.get_env("MOB_TEST_CAPTURE")

      File.mkdir_p!(tools)
      write_executable(Path.join(tools, "xcrun"), "#!/bin/sh\nexit 0\n")

      write_executable(
        Path.join(tools, "bash"),
        "#!/bin/sh\nprintf '%s' \"$MOB_SLIM_KEEP_LIBS\" > \"$MOB_TEST_CAPTURE\"\nexit 1\n"
      )

      System.put_env("PATH", tools <> ":" <> previous_path)
      System.put_env("MOB_CACHE_DIR", cache)
      System.put_env("MOB_TEST_CAPTURE", capture)

      try do
        Mix.ProjectStack.on_clean_slate(fn ->
          Mix.Project.in_project(:ios_release_scope, project, fn _ ->
            System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))
            prepare_ios_release_fixture(project)

            assert {:error, "release_device.sh failed — check output above"} =
                     MobDev.Release.build_ipa()
          end)
        end)
      after
        restore_env("PATH", previous_path)
        restore_env("MOB_CACHE_DIR", previous_cache)
        restore_env("MOB_TEST_CAPTURE", previous_capture)
      end

      assert capture |> File.read!() |> String.split() |> Enum.member?("inets")
    end
  end

  describe "invalid exclude_optional_apps value in mob.exs" do
    setup %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "mob.exs"),
        "import Config\nconfig :mob_dev, exclude_optional_apps: :igniter\n"
      )

      otp = Path.join(dir, "otp")
      File.mkdir_p!(Path.join(otp, "lib"))
      %{otp: otp}
    end

    test "raises on Android release where the key applies", %{tmp_dir: dir} do
      File.cd!(dir, fn ->
        assert_raise Mix.Error, ~r/exclude_optional_apps must be a list/, fn ->
          HotPush.runtime_lib_names(target: :android_release)
        end
      end)
    end

    test "does not raise on dev or iOS paths where the key is ignored", %{
      tmp_dir: dir,
      otp: otp
    } do
      File.cd!(dir, fn ->
        out =
          ExUnit.CaptureIO.capture_io(fn ->
            assert MapSet.member?(HotPush.runtime_lib_names(), "castore")
            assert MapSet.member?(OtpRequiredApps.for_project(otp, :ios), "castore")
            assert MapSet.member?(OtpRequiredApps.for_project(otp, :ios_release), "castore")
          end)

        assert out =~ "exclude_optional_apps only applies to Android release builds"
      end)
    end
  end

  describe "NifActivation.inactive_nif_plugins/2 target scoping" do
    test "flags excluded optional NIF plugin on dev and iOS release, not Android release", %{
      tmp_dir: dir
    } do
      project = setup_optional_nif_project(Path.join(dir, "opt"), false)

      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(:nif_scope_opt, project, fn _ ->
          System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))

          ExUnit.CaptureIO.capture_io(fn ->
            assert NifActivation.inactive_nif_plugins([]) == [:opt_nif_plugin]

            assert NifActivation.inactive_nif_plugins([], target: :ios_release) ==
                     [:opt_nif_plugin]

            assert NifActivation.inactive_nif_plugins([], target: :android_release) == []
          end)
        end)
      end)
    end

    test "still flags excluded NIF plugin on Android release when a required edge retains it", %{
      tmp_dir: dir
    } do
      req_project = setup_optional_nif_project(Path.join(dir, "req"), true)

      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(:nif_scope_req, req_project, fn _ ->
          System.put_env("MIX_BUILD_PATH", Path.join(req_project, "_build/prod"))

          ExUnit.CaptureIO.capture_io(fn ->
            assert NifActivation.inactive_nif_plugins([], target: :android_release) ==
                     [:opt_nif_plugin]
          end)
        end)
      end)
    end

    test "Android release forwards its target to the inactive-NIF warning", %{tmp_dir: dir} do
      project = setup_optional_nif_project(Path.join(dir, "android_warning"), false)
      File.mkdir_p!(Path.join(project, "android"))
      File.write!(Path.join(project, "android/gradlew"), "")

      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(:nif_scope_opt, project, fn _ ->
          System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))

          out =
            ExUnit.CaptureIO.capture_io(fn ->
              assert {:error, message} = MobDev.ReleaseAndroid.build_aab()
              assert message =~ "build.gradle"
            end)

          refute out =~ "installed plugins with NIFs are not activated"
        end)
      end)
    end

    @tag :macos_only
    test "iOS release forwards its target to the inactive-NIF warning", %{tmp_dir: dir} do
      project = setup_optional_nif_project(Path.join(dir, "ios_warning"), false)

      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(:nif_scope_opt, project, fn _ ->
          System.put_env("MIX_BUILD_PATH", Path.join(project, "_build/prod"))

          out =
            ExUnit.CaptureIO.capture_io(fn ->
              assert {:error, _message} = MobDev.Release.build_ipa()
            end)

          assert out =~ "installed plugins with NIFs are not activated"
          assert out =~ "opt_nif_plugin"
        end)
      end)
    end

    defp setup_optional_nif_project(root, also_required?) do
      carrier_dir = Path.join(root, "deps/carrier")
      tool_dir = Path.join(root, "deps/host_tool")
      plugin_dir = Path.join(root, "deps/opt_nif_plugin")
      File.mkdir_p!(carrier_dir)
      File.mkdir_p!(tool_dir)
      File.mkdir_p!(Path.join(plugin_dir, "priv"))

      File.write!(
        Path.join(plugin_dir, "priv/mob_plugin.exs"),
        ~s|%{name: :opt_nif_plugin, nifs: [%{module: :opt_nif_plugin_nif}]}\n|
      )

      File.write!(Path.join(plugin_dir, "mix.exs"), """
      defmodule OptNifPlugin.MixProject do
        use Mix.Project
        def project, do: [app: :opt_nif_plugin, version: "0.1.0"]
      end
      """)

      File.write!(Path.join(carrier_dir, "mix.exs"), """
      defmodule Carrier.MixProject do
        use Mix.Project
        def project do
          [
            app: :carrier,
            version: "0.1.0",
            deps: [{:opt_nif_plugin, path: "../opt_nif_plugin", optional: true}]
          ]
        end
      end
      """)

      File.write!(Path.join(tool_dir, "mix.exs"), """
      defmodule HostTool.MixProject do
        use Mix.Project
        def project do
          [
            app: :host_tool,
            version: "0.1.0",
            deps: [{:opt_nif_plugin, path: "../opt_nif_plugin"}]
          ]
        end
      end
      """)

      app_name = if also_required?, do: :nif_scope_req, else: :nif_scope_opt
      mod_suffix = if also_required?, do: "Req", else: "Opt"

      File.write!(Path.join(root, "mix.exs"), """
      defmodule NifScope#{mod_suffix}.MixProject do
        use Mix.Project
        def project do
          [
            app: #{inspect(app_name)},
            version: "0.1.0",
            deps: [
              {:carrier, path: "deps/carrier"},
              {:host_tool, path: "deps/host_tool", runtime: false}
            ]
          ]
        end
      end
      """)

      File.write!(Path.join(root, "mob.exs"), """
      import Config
      config :mob, acknowledge_unsafe_plugins: [:opt_nif_plugin]
      config :mob_dev, exclude_optional_apps: [:opt_nif_plugin]
      """)

      build = Path.join(root, "_build/prod")

      root_apps =
        if also_required?,
          do: [:kernel, :carrier, :opt_nif_plugin],
          else: [:kernel, :carrier]

      write_app_file(build, Atom.to_string(app_name), applications: root_apps)

      write_app_file(build, "carrier",
        applications: [:kernel, :opt_nif_plugin],
        optional_applications: [:opt_nif_plugin]
      )

      write_app_file(build, "opt_nif_plugin", applications: [:kernel])
      File.write!(Path.join(build, "lib/opt_nif_plugin/ebin/Elixir.OptNifPlugin.beam"), "beam")
      root
    end

    defp write_app_file(build, name, props) do
      ebin = Path.join([build, "lib", name, "ebin"])
      File.mkdir_p!(ebin)
      term = {:application, String.to_atom(name), [{:vsn, ~c"0.1.0"} | props]}
      File.write!(Path.join(ebin, "#{name}.app"), :io_lib.format("~p.~n", [term]))
    end
  end

  defp setup_optional_otp_project(root, app) do
    carrier_dir = Path.join(root, "deps/carrier")
    File.mkdir_p!(carrier_dir)

    File.write!(Path.join(carrier_dir, "mix.exs"), """
    defmodule Carrier.MixProject do
      use Mix.Project
      def project, do: [app: :carrier, version: "0.1.0"]
    end
    """)

    module = app |> Atom.to_string() |> Macro.camelize()

    File.write!(Path.join(root, "mix.exs"), """
    defmodule #{module}.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0", deps: [{:carrier, path: "deps/carrier"}]]
    end
    """)

    File.write!(Path.join(root, "mob.exs"), """
    import Config
    config :mob_dev,
      exclude_optional_apps: [:inets],
      mob_dir: #{inspect(root)},
      ios_bundle_id: "com.example.#{app}",
      ios_team_id: "TEAM123456",
      ios_dist_sign_identity: "Apple Distribution: Test (TEAM123456)",
      ios_dist_profile_uuid: "00000000-0000-0000-0000-000000000000"
    """)

    build = Path.join(root, "_build/prod")
    write_app_file(build, Atom.to_string(app), applications: [:kernel, :carrier])

    write_app_file(build, "carrier",
      applications: [:kernel, :inets],
      optional_applications: [:inets]
    )

    root
  end

  defp prepare_ios_release_fixture(project) do
    File.mkdir_p!(Path.join(project, "ios/.mob_build_inputs/ios_device"))
    File.mkdir_p!(Path.join(project, "priv/generated"))
    File.write!(Path.join(project, "priv/generated/driver_tab_ios.c"), "/* generated */\n")
    File.write!(Path.join(project, "ios/Info.plist"), minimal_info_plist())

    otp = MobDev.OtpDownloader.ios_device_otp_dir()
    File.mkdir_p!(Path.join(otp, "erts-17.1.1/lib"))
    File.write!(Path.join(otp, "erts-17.1.1/lib/crypto.a"), "")
    File.write!(Path.join(otp, "erts-17.1.1/lib/libcrypto.a"), "")

    for file <- ~w(epmd.c epmd_srv.c epmd_cli.c epmd.h epmd_int.h) do
      path = Path.join(otp, "erts/epmd/src/#{file}")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    write_otp_app(otp, "inets", "9.8.1", [:kernel])
    url = MobDev.OtpDownloader.download_url(Path.basename(otp))
    :ok = MobDev.Download.mark_verified(otp, MobDev.Download.Pins.sha256(url))
  end

  defp write_otp_app(root, name, version, applications) do
    dir = Path.join(root, "lib/#{name}-#{version}")
    File.mkdir_p!(Path.join(dir, "ebin"))

    term =
      {:application, String.to_atom(name),
       [vsn: String.to_charlist(version), applications: applications]}

    File.write!(Path.join([dir, "ebin", "#{name}.app"]), :io_lib.format("~p.~n", [term]))
    dir
  end

  defp write_executable(path, contents) do
    File.write!(path, contents)
    File.chmod!(path, 0o755)
  end

  defp minimal_info_plist do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict></dict></plist>
    """
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
