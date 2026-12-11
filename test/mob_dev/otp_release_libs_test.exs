defmodule MobDev.OtpReleaseLibsTest do
  use ExUnit.Case, async: true

  alias MobDev.{OtpAssetBundle, OtpReleaseLibs}

  @moduletag :tmp_dir

  describe "default_stripped/1" do
    test "Android's is the otp.zip's default list" do
      assert OtpReleaseLibs.default_stripped(:android) ==
               OtpAssetBundle.default_stripped_prefixes()
    end

    test "iOS strips Android's list plus common_test, mnesia, eldap, odbc and ssh" do
      android = OtpReleaseLibs.default_stripped(:android)
      ios = OtpReleaseLibs.default_stripped(:ios)

      assert ios -- android == ~w(common_test mnesia eldap odbc ssh)
      assert android -- ios == []
    end

    test "iOS drops the libs no Mob app uses" do
      # `ssh` stripped 2026-05-06 — empirical snapshot from a running pigeon
      # iOS-sim build showed 0 of 43 ssh modules ever loaded.
      for prefix <- ~w(megaco runtime_tools erl_interface os_mon wx et eunit
                       observer debugger diameter edoc tools snmp dialyzer
                       syntax_tools parsetools xmerl reltool inets ftp tftp
                       ssh) do
        assert prefix in OtpReleaseLibs.default_stripped(:ios)
      end
    end

    test "neither strips compiler (Ecto.Migrator) nor what the BEAM boots on" do
      # Regression guard for the 2026-05-21 TestFlight crash: without
      # :compiler, Ecto.Migrator cannot Code.compile_file the .exs
      # migrations and the BEAM dies during boot.
      for platform <- [:android, :ios],
          lib <- ~w(compiler kernel stdlib sasl crypto ssl public_key elixir logger) do
        refute lib in OtpReleaseLibs.default_stripped(platform),
               "#{platform} must not strip #{lib}"
      end
    end
  end

  describe "strip_set/3" do
    test "keeps a default lib the app needs, and says so" do
      {stripped, kept} = OtpReleaseLibs.strip_set(:android, ["kernel", "stdlib", "inets"])

      refute "inets" in stripped
      assert "snmp" in stripped
      assert kept == ["inets"]
    end

    test "strip_extra_prefixes wins over the required set, keep_prefixes over everything" do
      {stripped, kept} =
        OtpReleaseLibs.strip_set(:android, [:inets, :ssh],
          strip_extra_prefixes: [:inets, "ssh", "megaco"],
          keep_prefixes: ["snmp"]
        )

      assert "inets" in stripped
      assert "ssh" in stripped
      refute "snmp" in stripped
      assert Enum.count(stripped, &(&1 == "megaco")) == 1
      assert kept == []
    end
  end

  test "release_platform/1 maps every Android ABI and both iOS runtimes" do
    for abi <- [:android, :android_arm32, :android_x86_64],
        do: assert(OtpReleaseLibs.release_platform(abi) == :android)

    for runtime <- [:ios_sim, :ios_device],
        do: assert(OtpReleaseLibs.release_platform(runtime) == :ios)
  end

  describe "release_stripped/3" do
    setup %{tmp_dir: dir} do
      tree = Path.join(dir, "otp")
      write_app(tree, "needs_inets", "1.0", [:kernel, :stdlib, :inets])
      write_app(tree, "inets", "9.3", [:kernel, :stdlib])
      write_app(tree, "snmp", "5.20.6", [:kernel, :stdlib, :crypto])
      %{tree: tree}
    end

    test "a lib a dependency's .app requires is kept", %{tree: tree} do
      assert {:ok, stripped} =
               OtpReleaseLibs.release_stripped(:android, tree,
                 runtime_apps: ~w(kernel stdlib needs_inets),
                 mob_config: []
               )

      refute "inets" in stripped
      assert "snmp" in stripped
    end

    test "without that dependency, inets is stripped", %{tree: tree} do
      assert {:ok, stripped} =
               OtpReleaseLibs.release_stripped(:android, tree,
                 runtime_apps: ~w(kernel stdlib),
                 mob_config: []
               )

      assert "inets" in stripped
    end

    test "honours mob.exs's android_strip_extra_prefixes on Android only", %{tree: tree} do
      opts = [runtime_apps: ~w(kernel stdlib), mob_config: [android_strip_extra_prefixes: [:ssl]]]

      assert {:ok, android} = OtpReleaseLibs.release_stripped(:android, tree, opts)
      assert {:ok, ios} = OtpReleaseLibs.release_stripped(:ios, tree, opts)

      assert "ssl" in android
      refute "ssl" in ios
      assert "ssh" in ios
      refute "ssh" in android
    end

    test "an invalid android_strip_extra_prefixes is an error, not a raise", %{tree: tree} do
      assert {:error, message} =
               OtpReleaseLibs.release_stripped(:android, tree,
                 runtime_apps: ~w(kernel stdlib),
                 mob_config: [android_strip_extra_prefixes: :ssl]
               )

      assert message =~ "android_strip_extra_prefixes must be a list"
    end
  end

  defp write_app(tree, name, vsn, applications) do
    ebin = Path.join([tree, "lib", "#{name}-#{vsn}", "ebin"])
    File.mkdir_p!(ebin)

    app =
      {:application, String.to_atom(name),
       [vsn: String.to_charlist(vsn), applications: applications]}

    File.write!(Path.join(ebin, "#{name}.app"), :io_lib.format(~c"~p.~n", [app]))
  end
end
