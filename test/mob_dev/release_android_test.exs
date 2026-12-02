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

  describe "prune_excluded_apps!/4" do
    @describetag :tmp_dir

    test "removes an excluded Mix dep the release doesn't ship, and only that", %{tmp_dir: dir} do
      staging = Path.join(dir, "staging")
      build = Path.join(dir, "build")

      # pythonx: staged into the OTP tree by the native build, excluded.
      # jason: excluded but still shipped. inets: an OTP lib, not a Mix dep.
      for lib <- ~w(pythonx-0.4.7 jason-1.4.4 inets-9.3.2 kernel-11.0) do
        File.mkdir_p!(Path.join([staging, "lib", lib, "ebin"]))
      end

      for app <- ~w(pythonx jason), do: File.mkdir_p!(Path.join([build, "lib", app, "ebin"]))

      assert :ok =
               ReleaseAndroid.prune_excluded_apps!(
                 staging,
                 ~w(pythonx jason inets),
                 MapSet.new(~w(my_app jason)),
                 build
               )

      assert staging |> Path.join("lib") |> File.ls!() |> Enum.sort() ==
               ~w(inets-9.3.2 jason-1.4.4 kernel-11.0)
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

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
