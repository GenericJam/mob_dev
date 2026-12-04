defmodule MobDev.ReleaseAndroidTest do
  use ExUnit.Case, async: false

  alias MobDev.ReleaseAndroid

  describe "otp_zip_path/0" do
    # Regression guard: this used to point at the shared `src/main/assets/`
    # source set, which Gradle merges into every build variant. A release
    # build then left `otp.zip` behind where a subsequent debug build would
    # pick it up too — MobBridge.kt's extractOtpIfNeeded() re-extracts it on
    # the next app launch (keyed off PackageInfo.lastUpdateTime, which
    # changes on every reinstall), silently overwriting freshly pushed dev
    # BEAMs with the stale release snapshot. The zip must live under the
    # release-variant asset source set instead, which Gradle never merges
    # into debug builds.
    test "resolves under the release-variant asset source set, not shared main" do
      path = ReleaseAndroid.otp_zip_path()

      assert String.ends_with?(path, "android/app/src/release/assets/otp.zip")
      refute String.contains?(path, "src/main/assets")
    end
  end

  describe "exqlite_ebin!/2" do
    @describetag :tmp_dir

    test "reads exqlite from the given build path, not _build/dev", %{tmp_dir: dir} do
      ebin = Path.join([dir, "_build", "prod", "lib", "exqlite", "ebin"])
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "exqlite.app"), ~s|{application,exqlite,[{vsn,"0.30.1"}]}.|)

      assert {:ok, "0.30.1", ^ebin} =
               ReleaseAndroid.exqlite_ebin!(
                 MapSet.new(["exqlite"]),
                 Path.join([dir, "_build", "prod"])
               )
    end

    test "raises when the app ships exqlite but it is not compiled", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/exqlite is a runtime dependency/, fn ->
        ReleaseAndroid.exqlite_ebin!(MapSet.new(["exqlite"]), Path.join(dir, "_build/prod"))
      end
    end

    test "is :none when the app does not ship exqlite (stale lock entry)", %{tmp_dir: dir} do
      assert :none = ReleaseAndroid.exqlite_ebin!(MapSet.new(["ecto"]), dir)
    end
  end

  describe "add_exqlite!/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      build_path = Path.join(dir, "prod_build")
      previous = System.get_env("MIX_BUILD_PATH")
      System.put_env("MIX_BUILD_PATH", build_path)

      on_exit(fn -> restore_env("MIX_BUILD_PATH", previous) end)

      ebin = Path.join([build_path, "lib", "exqlite", "ebin"])
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "exqlite.app"), ~s|{application,exqlite,[{vsn,"0.42.1"}]}.|)
      File.write!(Path.join(ebin, "Elixir.Exqlite.beam"), "beam")

      :ok
    end

    test "stages exqlite from Mix.Project.build_path/0 by default", %{tmp_dir: dir} do
      staging = Path.join(dir, "staging")

      assert :ok = ReleaseAndroid.add_exqlite!(staging, MapSet.new(["exqlite"]))

      assert File.read!(Path.join(staging, "lib/exqlite-0.42.1/ebin/Elixir.Exqlite.beam")) ==
               "beam"
    end

    test "removes the runtime exqlite before staging the app version", %{tmp_dir: dir} do
      staging = Path.join(dir, "staging")
      File.mkdir_p!(Path.join(staging, "lib/exqlite-0.36.0/ebin"))

      assert :ok = ReleaseAndroid.add_exqlite!(staging, MapSet.new(["exqlite"]))

      refute File.exists?(Path.join(staging, "lib/exqlite-0.36.0"))
      assert File.dir?(Path.join(staging, "lib/exqlite-0.42.1"))
    end
  end

  describe "strip_extra_prefixes!/1" do
    test "is [] when unset and passes a list of names through" do
      assert ReleaseAndroid.strip_extra_prefixes!(nil) == []
      assert ReleaseAndroid.strip_extra_prefixes!([:mnesia, "ssh"]) == [:mnesia, "ssh"]
    end

    test "names the key when the value is not a list of names" do
      for bad <- [:mnesia, "ssh", [1]] do
        assert_raise Mix.Error, ~r/android_strip_extra_prefixes must be a list/, fn ->
          ReleaseAndroid.strip_extra_prefixes!(bad)
        end
      end
    end
  end

  describe "prune_otp_lib!/2" do
    @describetag :tmp_dir

    test "removes every version of the lib, and only that lib", %{tmp_dir: dir} do
      for lib <- ~w(exqlite-0.36.0 exqlite-0.37.0 exqlite_extra-1.0.0 kernel-11.0) do
        File.mkdir_p!(Path.join([dir, "lib", lib, "ebin"]))
      end

      assert :ok = ReleaseAndroid.prune_otp_lib!(dir, "exqlite")

      assert dir |> Path.join("lib") |> File.ls!() |> Enum.sort() ==
               ~w(exqlite_extra-1.0.0 kernel-11.0)
    end
  end

  describe "prune_staged_apps!/3" do
    @describetag :tmp_dir

    test "removes unshipped non-OTP staged libs without needing a _build dir, keeping OTP libs",
         %{tmp_dir: dir} do
      staging = Path.join(dir, "staging")

      # pythonx, nx_eigen, fine: staged into shared OTP cache, absent from _build.
      # jason: shipped runtime app. inets, kernel, elixir: OTP/Elixir bundled libs.
      for lib <-
            ~w(pythonx-0.4.7 nx_eigen-1.2.3 fine-0.5.0 jason-1.4.4 inets-9.3.2 kernel-11.0 elixir) do
        File.mkdir_p!(Path.join([staging, "lib", lib, "ebin"]))
      end

      assert :ok =
               ReleaseAndroid.prune_staged_apps!(
                 staging,
                 MapSet.new(~w(my_app jason)),
                 ~w(pythonx nx_eigen)
               )

      assert staging |> Path.join("lib") |> File.ls!() |> Enum.sort() ==
               ~w(elixir inets-9.3.2 jason-1.4.4 kernel-11.0)
    end

    test "retains nx_eigen's fine companion when nx_eigen ships, even when fine is listed",
         %{tmp_dir: dir} do
      staging = Path.join(dir, "staging")

      for lib <- ~w(nx_eigen-1.2.3 fine-0.5.0 pythonx-0.4.7 kernel-11.0) do
        File.mkdir_p!(Path.join([staging, "lib", lib, "ebin"]))
      end

      assert :ok =
               ReleaseAndroid.prune_staged_apps!(
                 staging,
                 MapSet.new(~w(my_app nx_eigen)),
                 ~w(fine pythonx)
               )

      assert staging |> Path.join("lib") |> File.ls!() |> Enum.sort() ==
               ~w(fine-0.5.0 kernel-11.0 nx_eigen-1.2.3)
    end
  end

  describe "build_zip/5" do
    @describetag :tmp_dir

    test "passes android_strip_extra_prefixes through and lets it override required apps", %{
      tmp_dir: dir
    } do
      staging = fake_otp_tree(dir)
      baseline = Path.join(dir, "baseline.zip")
      target = Path.join(dir, "otp.zip")
      required = MapSet.new(["inets", "eex"])

      assert {:ok, baseline_info} =
               ReleaseAndroid.build_zip(staging, baseline, true, [], required)

      assert "inets" in baseline_info.kept_required
      assert zip_listing(baseline) =~ "lib/inets-9.3.2/"
      assert zip_listing(baseline) =~ "lib/eex-1.20.0/"

      assert {:ok, info} =
               ReleaseAndroid.build_zip(
                 staging,
                 target,
                 true,
                 [android_strip_extra_prefixes: ["inets", "eex"]],
                 required
               )

      refute zip_listing(target) =~ "lib/inets-9.3.2/"
      refute zip_listing(target) =~ "lib/eex-1.20.0/"
      refute "inets" in info.kept_required
    end
  end

  describe "stage_and_zip/5" do
    @describetag :tmp_dir

    test "removes its staging directory when building the zip raises", %{tmp_dir: dir} do
      otp = Path.join(dir, "otp")
      tmp_dir = Path.join(dir, "tmp")
      build_path = Path.join(dir, "prod_build")
      File.mkdir_p!(Path.join(otp, "erts-17.1.1/lib"))
      File.mkdir_p!(tmp_dir)

      previous = System.get_env("MIX_BUILD_PATH")
      System.put_env("MIX_BUILD_PATH", build_path)
      on_exit(fn -> restore_env("MIX_BUILD_PATH", previous) end)

      File.cd!(dir, fn ->
        assert_raise Mix.Error, ~r/android_strip_extra_prefixes must be a list/, fn ->
          ReleaseAndroid.stage_and_zip(
            otp,
            "mob_dev",
            true,
            [android_strip_extra_prefixes: :invalid],
            tmp_dir
          )
        end

        refute File.exists?(Path.join(dir, "android"))
      end)

      assert File.ls!(tmp_dir) == []
    end

    test "excludes stale cached OTP apps and compiled optional apps, drops unneeded OTP deps, and leaves shared cache intact",
         %{tmp_dir: dir} do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_excl, otp,
          root_apps: [:kernel, :stdlib, :elixir, :carrier],
          carrier_optional: [:pythonx, :opt_tool],
          mob_exs:
            "import Config\nconfig :mob_dev, exclude_optional_apps: [:pythonx, :opt_tool]\n"
        )

      assert listing =~ "rel_excl/Elixir.RelExcl.beam"
      refute listing =~ "lib/pythonx-0.5.1/"
      refute listing =~ "Elixir.OptTool.beam"
      refute listing =~ "lib/inets-9.8.1/"
      assert File.dir?(Path.join(otp, "lib/pythonx-0.5.1"))
    end

    test "prunes cross-project or removed apps from shared cache even without exclude_optional_apps",
         %{tmp_dir: dir} do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_clean, otp,
          root_apps: [:kernel, :stdlib, :elixir, :carrier],
          carrier_optional: [],
          mob_exs: "import Config\n"
        )

      refute listing =~ "lib/pythonx-0.5.1/"
      refute listing =~ "lib/nx_eigen-1.2.3/"
      refute listing =~ "lib/fine-0.5.0/"
      refute listing =~ "lib/inets-9.8.1/"
      assert File.dir?(Path.join(otp, "lib/nx_eigen-1.2.3"))
    end

    test "required-edge override retains excluded apps and the OTP libs they need", %{
      tmp_dir: dir
    } do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_req, otp,
          root_apps: [:kernel, :stdlib, :elixir, :carrier, :pythonx, :opt_tool],
          carrier_optional: [:pythonx, :opt_tool],
          mob_exs:
            "import Config\nconfig :mob_dev, exclude_optional_apps: [:pythonx, :opt_tool]\n"
        )

      assert listing =~ "lib/pythonx-0.5.1/ebin/pythonx.app"
      assert listing =~ "rel_req/Elixir.OptTool.beam"
      assert listing =~ "lib/inets-9.8.1/ebin/inets.app"
    end

    test "default keeps compiled optional apps but not stale cached optional apps", %{
      tmp_dir: dir
    } do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_def, otp,
          root_apps: [:kernel, :stdlib, :elixir, :carrier],
          carrier_optional: [:pythonx, :opt_tool],
          mob_exs: "import Config\n"
        )

      refute listing =~ "lib/pythonx-0.5.1/ebin/pythonx.app"
      assert listing =~ "rel_def/Elixir.OptTool.beam"
      assert listing =~ "lib/inets-9.8.1/ebin/inets.app"
    end

    test "ships Insider's environment as production, baked into the staging copy, not _build",
         %{tmp_dir: dir} do
      otp = build_shared_cached_otp(dir)

      run_project_stage_and_zip(dir, :rel_ins, otp,
        root_apps: [:kernel, :stdlib, :elixir, :carrier],
        carrier_optional: [],
        mob_exs: "import Config\n",
        # The app's own development setting: a release must replace it
        # (tests run in MIX_ENV=test, so set it unconditionally).
        config_exs: "import Config\nconfig :insider, :environment, :development\n"
      )

      project = Path.join(dir, "rel_ins")
      zip = Path.join(project, "android/app/src/release/assets/otp.zip")

      {:ok, [{_, shipped}]} =
        :zip.unzip(String.to_charlist(zip), [
          :memory,
          file_list: [~c"rel_ins/mob_app_config.beam"]
        ])

      assert baked_insider(shipped) == [environment: :production]

      # _build keeps the dev config, which `mix mob.watch` may rewrite at any time.
      in_build = Path.join(project, "_build/prod/lib/rel_ins/ebin/mob_app_config.beam")
      assert baked_insider(File.read!(in_build)) == [environment: :development]
    end

    test "no-slim still removes an excluded optional OTP app", %{tmp_dir: dir} do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_no_slim_excl, otp,
          root_apps: [:kernel, :stdlib, :elixir, :carrier],
          carrier_optional: [:inets],
          slim: false,
          mob_exs: "import Config\nconfig :mob_dev, exclude_optional_apps: [:inets]\n"
        )

      refute listing =~ "lib/inets-9.8.1/"
      assert listing =~ "lib/kernel-11.0/"
      assert listing =~ "lib/stdlib-8.1/"
    end

    test "a required OTP root survives exclusion with no-slim", %{tmp_dir: dir} do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_no_slim_req, otp,
          root_apps: [:kernel, :stdlib, :elixir, :carrier, :inets],
          carrier_optional: [:inets],
          slim: false,
          mob_exs: "import Config\nconfig :mob_dev, exclude_optional_apps: [:inets]\n"
        )

      assert listing =~ "lib/inets-9.8.1/ebin/inets.app"
    end

    test "nx_eigen keeps its implicit fine companion even when fine is listed", %{
      tmp_dir: dir
    } do
      otp = build_shared_cached_otp(dir)

      listing =
        run_project_stage_and_zip(dir, :rel_nx_fine, otp,
          root_apps: [:kernel, :stdlib, :elixir, :nx_eigen],
          carrier_optional: [],
          mob_exs: "import Config\nconfig :mob_dev, exclude_optional_apps: [:fine]\n"
        )

      assert listing =~ "lib/nx_eigen-1.2.3/ebin/nx_eigen.app"
      assert listing =~ "lib/fine-0.5.0/ebin/fine.app"
    end

    test "does not mask a missing compiled exqlite dep with the cached OTP copy", %{tmp_dir: dir} do
      otp = build_shared_cached_otp(dir)
      write_otp_app(otp, "exqlite", "0.36.0", [:kernel])

      assert_raise Mix.Error, ~r/exqlite is a runtime dependency/, fn ->
        run_project_stage_and_zip(dir, :rel_exq, otp,
          root_apps: [:kernel, :stdlib, :elixir, :exqlite],
          carrier_optional: [],
          mob_exs: "import Config\n"
        )
      end
    end
  end

  defp fake_otp_tree(dir) do
    root = Path.join(dir, "otp")
    File.mkdir_p!(Path.join(root, "erts-17.1.1/lib"))

    for {name, vsn} <- [{"inets", "9.3.2"}, {"eex", "1.20.0"}] do
      ebin = Path.join(root, "lib/#{name}-#{vsn}/ebin")
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "#{name}.app"), "{application,#{name},[{vsn,\"#{vsn}\"}]}.")
    end

    root
  end

  defp zip_listing(path) do
    {listing, 0} = System.cmd("unzip", ["-l", path], stderr_to_stdout: true)
    listing
  end

  # The `:insider` config a `mob_app_config` BEAM gives the device.
  defp baked_insider(beam) do
    {:module, mod} = :code.load_binary(:mob_app_config, ~c"mob_app_config.beam", beam)
    # apply/3: the module doesn't exist when this file compiles.
    apply(mod, :config, [])[:insider]
  after
    :code.purge(:mob_app_config)
    :code.delete(:mob_app_config)
    :code.purge(:mob_app_config)
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  # Shared cached OTP tree carrying OTP/Elixir libs plus stale non-OTP libs
  # (`pythonx`, `nx_eigen`, `fine`) that have NO directory under `_build`.
  defp build_shared_cached_otp(dir) do
    otp = Path.join(dir, "shared_otp_cache")
    File.mkdir_p!(Path.join(otp, "erts-17.1.1/lib"))

    write_otp_app(otp, "kernel", "11.0", [])
    write_otp_app(otp, "stdlib", "8.1", [:kernel])
    write_otp_app(otp, "inets", "9.8.1", [:kernel, :stdlib])
    write_otp_app(otp, "pythonx", "0.5.1", [:kernel, :stdlib, :inets])
    write_otp_app(otp, "nx_eigen", "1.2.3", [:kernel, :stdlib])
    write_otp_app(otp, "fine", "0.5.0", [:kernel, :stdlib])

    elixir_ebin = Path.join(otp, "lib/elixir/ebin")
    File.mkdir_p!(elixir_ebin)
    File.write!(Path.join(elixir_ebin, "elixir.app"), ~s|{application,elixir,[{vsn,"1.20.1"}]}.|)
    File.write!(Path.join(elixir_ebin, "elixir.beam"), valid_beam(:elixir_stub))

    otp
  end

  defp write_otp_app(otp, name, vsn, apps) do
    ebin = Path.join(otp, "lib/#{name}-#{vsn}/ebin")
    File.mkdir_p!(ebin)

    term =
      {:application, String.to_atom(name), [vsn: String.to_charlist(vsn), applications: apps]}

    File.write!(Path.join(ebin, "#{name}.app"), :io_lib.format("~p.~n", [term]))
    File.write!(Path.join(ebin, "#{name}_mod.beam"), valid_beam(:"#{name}_mod"))
  end

  defp run_project_stage_and_zip(dir, app_atom, otp, opts) do
    project = Path.join(dir, Atom.to_string(app_atom))
    tmp = Path.join(dir, "tmp_#{app_atom}")
    build = Path.join(project, "_build/prod")
    compile_path = Path.join([build, "lib", Atom.to_string(app_atom), "ebin"])
    carrier_dir = Path.join(project, "deps/carrier")
    File.mkdir_p!(tmp)
    File.mkdir_p!(carrier_dir)

    File.write!(Path.join(carrier_dir, "mix.exs"), """
    defmodule Carrier.MixProject do
      use Mix.Project
      def project, do: [app: :carrier, version: "0.1.0"]
    end
    """)

    camel = app_atom |> Atom.to_string() |> Macro.camelize()

    File.write!(Path.join(project, "mix.exs"), """
    defmodule #{camel}.MixProject do
      use Mix.Project
      def project do
        [
          app: #{inspect(app_atom)},
          version: "0.1.0",
          deps: [{:carrier, path: "deps/carrier"}]
        ]
      end
    end
    """)

    File.write!(Path.join(project, "mob.exs"), Keyword.fetch!(opts, :mob_exs))

    if config_exs = opts[:config_exs] do
      File.mkdir_p!(Path.join(project, "config"))
      File.write!(Path.join(project, "config/config.exs"), config_exs)
    end

    write_build_app(
      compile_path,
      Atom.to_string(app_atom),
      :"Elixir.#{camel}",
      applications: Keyword.fetch!(opts, :root_apps)
    )

    optional = Keyword.fetch!(opts, :carrier_optional)

    write_build_app(
      Path.join(build, "lib/carrier/ebin"),
      "carrier",
      Elixir.Carrier,
      applications: [:kernel | optional],
      optional_applications: optional
    )

    # `opt_tool` IS compiled in `_build` (unlike `pythonx`, which lives only in
    # the shared OTP cache) and requires `inets`.
    write_build_app(
      Path.join(build, "lib/opt_tool/ebin"),
      "opt_tool",
      Elixir.OptTool,
      applications: [:kernel, :inets]
    )

    previous = System.get_env("MIX_BUILD_PATH")

    try do
      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(app_atom, project, fn _ ->
          System.put_env("MIX_BUILD_PATH", build)

          ExUnit.CaptureIO.capture_io(fn ->
            assert {:ok, _info} =
                     ReleaseAndroid.stage_and_zip(
                       otp,
                       Atom.to_string(app_atom),
                       Keyword.get(opts, :slim, true),
                       [],
                       tmp
                     )
          end)

          zip_listing(ReleaseAndroid.otp_zip_path())
        end)
      end)
    after
      restore_env("MIX_BUILD_PATH", previous)
    end
  end

  defp write_build_app(ebin, name, mod, props) do
    File.mkdir_p!(ebin)
    term = {:application, String.to_atom(name), [{:vsn, ~c"0.1.0"} | props]}
    File.write!(Path.join(ebin, "#{name}.app"), :io_lib.format("~p.~n", [term]))
    File.write!(Path.join(ebin, "#{mod}.beam"), valid_beam(mod))
  end

  defp valid_beam(module) do
    forms = [
      {:attribute, 1, :module, module},
      {:attribute, 2, :export, [{:ok, 0}]},
      {:function, 3, :ok, 0, [{:clause, 3, [], [], [{:atom, 3, :ok}]}]}
    ]

    {:ok, ^module, binary} = :compile.forms(forms, [:debug_info])
    binary
  end
end
