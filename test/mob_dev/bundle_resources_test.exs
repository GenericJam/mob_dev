defmodule MobDev.BundleResourcesTest do
  # Changes the working directory: the build reads the project from it.
  use ExUnit.Case, async: false

  alias MobDev.NativeBuild

  @plist """
  <?xml version="1.0" encoding="UTF-8"?>
  <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
  <plist version="1.0">
  <dict>
      <key>CFBundleIdentifier</key>
      <string>placeholder</string>
  </dict>
  </plist>
  """

  setup do
    cwd = File.cwd!()
    dir = Path.join(System.tmp_dir!(), "bundle_resources_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ios"))
    File.cd!(dir)

    on_exit(fn ->
      File.cd!(cwd)
      File.rm_rf!(dir)
    end)

    File.write!(Path.join(dir, "ios/Info.plist"), @plist)

    {:ok, dir: dir, app: Path.join(dir, "Build/App.app")}
  end

  defp write_resources do
    File.mkdir_p!("ios/fr.lproj")
    File.write!("ios/fr.lproj/InfoPlist.strings", ~s("NSCameraUsageDescription" = "Photo";\n))
    File.write!("ios/PrivacyInfo.xcprivacy", "<plist/>")
  end

  defp assert_resources(app) do
    assert File.read!(Path.join(app, "fr.lproj/InfoPlist.strings")) =~
             "NSCameraUsageDescription"

    assert File.read!(Path.join(app, "PrivacyInfo.xcprivacy")) == "<plist/>"
  end

  test "copies each ios/<lang>.lproj and the privacy manifest to the bundle's root", %{app: app} do
    File.mkdir_p!(app)
    File.mkdir_p!("ios/fr.lproj")
    File.write!("ios/fr.lproj/InfoPlist.strings", ~s("NSCameraUsageDescription" = "Photo";\n))
    File.mkdir_p!("ios/en.lproj")
    File.write!("ios/en.lproj/InfoPlist.strings", ~s("NSCameraUsageDescription" = "Photo";\n))
    File.write!("ios/PrivacyInfo.xcprivacy", "<plist/>")
    # Not a localization: left out.
    File.write!("ios/notes.lproj", "a file, not a directory")

    assert NativeBuild.copy_bundle_resources!(app) == :ok

    assert File.read!(Path.join(app, "fr.lproj/InfoPlist.strings")) =~ "NSCameraUsageDescription"
    assert File.exists?(Path.join(app, "en.lproj/InfoPlist.strings"))
    assert File.read!(Path.join(app, "PrivacyInfo.xcprivacy")) == "<plist/>"
    refute File.exists?(Path.join(app, "notes.lproj"))
  end

  test "dereferences a symlinked ios/<lang>.lproj into a real directory", %{app: app} do
    File.mkdir_p!(app)
    File.mkdir_p!("ios/fr-resources")
    File.write!("ios/fr-resources/InfoPlist.strings", ~s("NSCameraUsageDescription" = "Photo";\n))
    File.ln_s!("fr-resources", "ios/fr.lproj")

    assert NativeBuild.copy_bundle_resources!(app) == :ok

    bundled = Path.join(app, "fr.lproj")
    assert {:ok, %File.Stat{type: :directory}} = File.lstat(bundled)
    assert File.read!(Path.join(bundled, "InfoPlist.strings")) =~ "NSCameraUsageDescription"
  end

  test "an app with neither copies nothing", %{app: app} do
    File.mkdir_p!(app)
    assert NativeBuild.copy_bundle_resources!(app) == :ok
    assert File.ls!(app) == []
  end

  @tag :macos_only
  test "the simulator bundle build step copies resources", %{dir: dir} do
    write_resources()
    binary = Path.join(dir, "Demo")
    build_dir = Path.join(dir, "sim-build")
    app = Path.join(build_dir, "Demo.app")
    File.write!(binary, "mach-o")

    ExUnit.CaptureIO.capture_io(fn ->
      assert {:ok, ^app} =
               NativeBuild.bundle_ios_app(
                 binary,
                 "Demo",
                 [bundle_id: "com.example.demo"],
                 build_dir
               )
    end)

    assert_resources(app)
  end

  @tag :macos_only
  test "the physical-device bundle build step copies resources", %{dir: dir} do
    write_resources()
    binary = Path.join(dir, "MobDev")
    build_dir = Path.join(dir, "device-build")
    app = Path.join(build_dir, "MobDev.app")
    otp_root = Path.join(dir, "otp")
    File.write!(binary, "mach-o")

    for subdir <- ["lib", "releases", "mob_dev"] do
      File.mkdir_p!(Path.join(otp_root, subdir))
    end

    ExUnit.CaptureIO.capture_io(fn ->
      assert {:ok, ^app} =
               NativeBuild.bundle_ios_device_app(
                 binary,
                 otp_root,
                 [bundle_id: "com.example.mobdev"],
                 build_dir
               )
    end)

    assert_resources(app)
  end
end
