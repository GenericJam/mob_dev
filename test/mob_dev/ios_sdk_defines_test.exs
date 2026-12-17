defmodule MobDev.IosSdkDefinesTest do
  # MOB-201: the compile-time switch for mob's code against newer iOS SDKs.
  # The native build reads the version of the SDK it compiles against and
  # passes one MOB_IOS_SDK_<MAJOR>_<MINOR> define per gate that version meets.
  use ExUnit.Case, async: true

  alias Mix.Tasks.Mob.Doctor
  alias MobDev.{NativeBuild, Release, Toolchain}

  defp defines_for(sdk_output) do
    {:ok, version} = Toolchain.ios_sdk_version_from_result("iphonesimulator", {sdk_output, 0})
    Toolchain.ios_sdk_defines(version)
  end

  describe "the SDK version a build compiles against → its defines" do
    test "27.1 and later SDKs define MOB_IOS_SDK_27_1" do
      for out <- ["27.1\n", "27.3\n", "27.10\n", "28.0\n", "27.1.1\n"] do
        assert defines_for(out) == ["MOB_IOS_SDK_27_1"], out
      end
    end

    test "older SDKs define nothing" do
      for out <- ["27.0\n", "27.0.9\n", "26.5\n", "26.6\n", "17.0\n"] do
        assert defines_for(out) == [], out
      end
    end

    test "an unknown version meets no gate" do
      assert Toolchain.ios_sdk_defines(nil) == []
    end

    test "xcrun's warnings before the version are skipped, as doctor's SDK row skips them" do
      assert defines_for("xcrun: warning: some note\n27.3\n") == ["MOB_IOS_SDK_27_1"]
    end

    test "a failed or unparseable xcrun is an error that names the SDK, not an empty set" do
      assert {:error, msg} =
               Toolchain.ios_sdk_version_from_result(
                 "/sdks/iPhoneSimulator27.3.sdk",
                 {"xcrun: error: unable to lookup item 'SDKVersion'\n", 1}
               )

      assert msg =~ "xcrun --sdk /sdks/iPhoneSimulator27.3.sdk --show-sdk-version failed"
      assert msg =~ "unable to lookup item"

      assert {:error, msg} = Toolchain.ios_sdk_version_from_result("iphoneos", {"garbage\n", 0})
      assert msg =~ "could not parse the version of iOS SDK iphoneos"
    end

    test "a gate's name carries its patch level only when it has one" do
      assert Toolchain.ios_sdk_define({27, 1, 0}) == "MOB_IOS_SDK_27_1"
      assert Toolchain.ios_sdk_define({28, 0, 0}) == "MOB_IOS_SDK_28_0"
      assert Toolchain.ios_sdk_define({27, 1, 2}) == "MOB_IOS_SDK_27_1_2"
    end
  end

  describe "doctor's iPhone Duo verdict agrees with the switch" do
    test "Duo is supported exactly when the SDK compiles mob's Duo code in" do
      assert Toolchain.duo_sdk_define() == "MOB_IOS_SDK_27_1"

      for sdk <- [{26, 5, 0}, {27, 0, 0}, {27, 0, 9}, {27, 1, 0}, {27, 3, 0}, {28, 0, 0}, nil] do
        assert Toolchain.duo_supported?({27, 3, 0}, sdk) ==
                 Toolchain.duo_sdk_define() in Toolchain.ios_sdk_defines(sdk),
               inspect(sdk)
      end
    end
  end

  describe "NativeBuild.ios_sdk_define_args/2" do
    @current ~S"""
    const ios_sdk_defines = b.option([]const u8, "ios_sdk_defines", "...") orelse "";
    """
    @pre_201 ~S"""
    const plugin_static_libs = b.option([]const u8, "plugin_static_libs", "...") orelse "";
    """

    test "a build file with the option gets every define, comma-separated" do
      assert NativeBuild.ios_sdk_define_args(["MOB_IOS_SDK_27_1", "MOB_IOS_SDK_28_0"], @current) ==
               {:ok, ["-Dios_sdk_defines=MOB_IOS_SDK_27_1,MOB_IOS_SDK_28_0"]}
    end

    test "no gate met: no arg, whatever the build file" do
      assert NativeBuild.ios_sdk_define_args([], @current) == {:ok, []}
      assert NativeBuild.ios_sdk_define_args([], @pre_201) == {:ok, []}
    end

    test "a build file from before the option is stale, not handed an option Zig rejects" do
      assert NativeBuild.ios_sdk_define_args(["MOB_IOS_SDK_27_1"], @pre_201) == :stale
    end
  end

  describe "Doctor.__ios_sdk_defines_check__/2" do
    test "warns about a build file without the option, naming what's compiled out" do
      assert [{:warn, "iOS SDK defines (ios/build.zig)", detail, fix}] =
               Doctor.__ios_sdk_defines_check__("ios/build.zig", @pre_201)

      assert detail =~ "MOB_IOS_SDK_27_1"
      assert detail =~ "compiled out"
      assert fix =~ "build_device.zig.eex"
    end

    test "a build file with the option passes" do
      assert Doctor.__ios_sdk_defines_check__("ios/build_device.zig", @current) == []
    end
  end

  describe "Release.ios_sdk_release_env/1" do
    test "one -D flag per define, space-separated for the script to word-split" do
      assert Release.ios_sdk_release_env(["MOB_IOS_SDK_27_1", "MOB_IOS_SDK_28_0"]) ==
               {"MOB_IOS_SDK_DEFINES", "-DMOB_IOS_SDK_27_1 -DMOB_IOS_SDK_28_0"}

      assert Release.ios_sdk_release_env([]) == {"MOB_IOS_SDK_DEFINES", ""}
    end
  end
end
