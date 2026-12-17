defmodule MobDev.XcodeLiveTest do
  # MOB-201: runs `mix mob.doctor` against the real Xcode the environment
  # selects (DEVELOPER_DIR) and checks the Xcode, iOS SDK and iPhone Duo rows it
  # prints, so the task is checked on actual `xcodebuild` / `xcrun` output,
  # including Xcode 27.1's, which the dev Mac doesn't have. Excluded by default
  # (test_helper.exs); the `xcode` lane in .github/workflows/test.yml runs it
  # with the expectations set:
  #
  #   MOB_EXPECT_XCODE=27.1 MOB_EXPECT_IOS_SDK=27.1 MOB_EXPECT_DUO=ok \
  #     mix test --only xcode_live
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  # The whole task runs, including `xcrun simctl` and `adb` device probes,
  # which can take minutes on a busy Mac.
  @moduletag :xcode_live
  @moduletag timeout: :timer.minutes(10)

  test "mix mob.doctor reports the selected Xcode, its iOS SDK and Duo support" do
    xcode = System.fetch_env!("MOB_EXPECT_XCODE")
    sdk = System.fetch_env!("MOB_EXPECT_IOS_SDK")

    duo =
      case System.fetch_env!("MOB_EXPECT_DUO") do
        "ok" -> "✓ iPhone Duo — supported (Xcode #{xcode}, iOS SDK #{sdk})"
        "warn" -> "⚠ iPhone Duo — unsupported (needs Xcode 27.1+) — selected: Xcode #{xcode}"
      end

    # Outside a mob project other sections fail and the task raises; the
    # Tools section is printed before that.
    output =
      capture_io(fn ->
        try do
          Mix.Tasks.Mob.Doctor.run([])
        rescue
          Mix.Error -> :ok
        end
      end)

    lines = output |> String.replace(Regex.compile!("\e\\[[0-9;]*m"), "") |> String.split("\n")

    assert Enum.any?(lines, &String.starts_with?(&1, "  ✓ Xcode — #{xcode} (")), output
    assert "  ✓ iOS SDK — #{sdk}" in lines, output
    assert Enum.any?(lines, &String.starts_with?(&1, "  " <> duo)), output
  end

  # MOB-201: the defines the native build passes for each real SDK, and what
  # they do to Swift and ObjC that name iOS 27.1 API. On an older SDK the
  # define must be off, or the probes don't compile (UIHingeInteraction isn't
  # declared there); on 27.1+ it must be on and the gated code compiled in.
  @swift_probe """
  import UIKit
  #if MOB_IOS_SDK_27_1
  @available(iOS 27.1, *)
  public func mobSdkProbeHinge() -> AnyClass { UIHingeInteraction.self }
  @_cdecl("mob_swift_probe_27_1") public func mobSwiftProbeIn() -> Int32 { 1 }
  #else
  @_cdecl("mob_swift_probe_fallback") public func mobSwiftProbeOut() -> Int32 { 0 }
  #endif
  """

  @objc_probe """
  #import <UIKit/UIKit.h>
  #ifdef MOB_IOS_SDK_27_1
  API_AVAILABLE(ios(27.1)) Class mob_objc_probe_27_1(void) { return [UIHingeInteraction class]; }
  #else
  int mob_objc_probe_fallback(void) { return 0; }
  #endif
  """

  @tag :tmp_dir
  test "each SDK's defines compile the 27.1-gated Swift and ObjC in only on 27.1+", %{
    tmp_dir: tmp
  } do
    duo? = System.fetch_env!("MOB_EXPECT_DUO") == "ok"
    File.write!(Path.join(tmp, "probe.swift"), @swift_probe)
    File.write!(Path.join(tmp, "probe.m"), @objc_probe)

    for {sdk, target} <- [
          {"iphonesimulator", "arm64-apple-ios17.0-simulator"},
          {"iphoneos", "arm64-apple-ios17.0"}
        ] do
      # NativeBuild's path: the sdkroot it passes as -Dsdkroot, its version.
      {sdkroot, 0} = System.cmd("xcrun", ["--sdk", sdk, "--show-sdk-path"])
      {:ok, version} = MobDev.Toolchain.ios_sdk_version(String.trim(sdkroot))
      defines = MobDev.Toolchain.ios_sdk_defines(version)
      assert defines == if(duo?, do: ["MOB_IOS_SDK_27_1"], else: []), sdk
      flags = Enum.map(defines, &"-D#{&1}")

      swift_o = Path.join(tmp, "#{sdk}_swift.o")
      objc_o = Path.join(tmp, "#{sdk}_objc.o")

      {out, status} =
        System.cmd(
          "xcrun",
          ["-sdk", sdk, "swiftc", "-target", target, "-parse-as-library"] ++
            flags ++ ["-c", Path.join(tmp, "probe.swift"), "-o", swift_o],
          stderr_to_stdout: true
        )

      assert status == 0, "swiftc (#{sdk} #{MobDev.Toolchain.format_version(version)}): #{out}"

      {out, status} =
        System.cmd(
          "xcrun",
          ["-sdk", sdk, "cc", "-target", target, "-fobjc-arc", "-fmodules"] ++
            flags ++ ["-c", Path.join(tmp, "probe.m"), "-o", objc_o],
          stderr_to_stdout: true
        )

      assert status == 0, "cc (#{sdk} #{MobDev.Toolchain.format_version(version)}): #{out}"

      for {object, prefix} <- [{swift_o, "mob_swift_probe"}, {objc_o, "mob_objc_probe"}] do
        {nm, 0} = System.cmd("nm", ["-j", object])
        symbols = String.split(nm, "\n", trim: true)
        assert "_#{prefix}_27_1" in symbols == duo?, "#{sdk}: #{nm}"
        assert "_#{prefix}_fallback" in symbols != duo?, "#{sdk}: #{nm}"
      end
    end
  end
end
