defmodule MobDev.AppOrientationTest do
  use ExUnit.Case, async: true

  alias MobDev.{AppOrientation, IosLayoutPlist}

  # mob_new's MainActivity, as CaraScan carried it before this setting.
  @manifest """
  <manifest xmlns:android="http://schemas.android.com/apk/res/android">
      <application>
          <!-- <activity android:name=".Old" android:screenOrientation="landscape"> -->
          <activity android:name=".MainActivity"
              android:exported="true"
              android:launchMode="singleTop"
              android:screenOrientation="portrait"
              android:configChanges="orientation|screenSize">
              <intent-filter>
                  <action android:name="android.intent.action.MAIN"/>
                  <category android:name="android.intent.category.LAUNCHER"/>
              </intent-filter>
          </activity>
          <activity android:name="io.mob.scanner.MobScannerActivity"
              android:screenOrientation="fullSensor" />
      </application>
  </manifest>
  """

  defp main_orientation(manifest) do
    {:ok, _start, tag} = MobDev.UrlSchemes.main_activity_tag(manifest)

    case Regex.run(~r/android:screenOrientation="([^"]*)"/, tag) do
      [_, value] -> value
      nil -> nil
    end
  end

  describe "android_manifest/2" do
    test "sets the launcher activity, replacing what it had, and nothing else" do
      out = AppOrientation.android_manifest(@manifest, :portrait)
      assert main_orientation(out) == "userPortrait"

      assert out =~
               ~s(android:name="io.mob.scanner.MobScannerActivity"\n            android:screenOrientation="fullSensor")

      assert out =~
               ~s(<!-- <activity android:name=".Old" android:screenOrientation="landscape"> -->)

      assert AppOrientation.android_manifest(out, :portrait) == out

      assert main_orientation(AppOrientation.android_manifest(out, :landscape)) == "userLandscape"
    end

    test ":all lets the activity rotate by removing the attribute; nil leaves the manifest alone" do
      out = AppOrientation.android_manifest(@manifest, :all)
      assert main_orientation(out) == nil
      assert out =~ ~s(android:launchMode="singleTop"\n            android:configChanges=)
      assert AppOrientation.android_manifest(@manifest, nil) == @manifest
    end

    test "adds the attribute on its own line, indented like the others" do
      bare = String.replace(@manifest, ~s(            android:screenOrientation="portrait"\n), "")
      out = AppOrientation.android_manifest(bare, :landscape)

      assert out =~
               ~s(<activity android:name=".MainActivity"\n            android:screenOrientation="userLandscape"\n            android:exported="true")
    end

    test "a one-line activity tag gets it before the >" do
      one_line =
        String.replace(
          @manifest,
          ~r/<activity android:name=".MainActivity"[^>]*>/s,
          ~s(<activity android:name=".MainActivity">)
        )

      assert AppOrientation.android_manifest(one_line, :portrait) =~
               ~s(<activity android:name=".MainActivity" android:screenOrientation="userPortrait">)
    end

    test "a launcher <activity-alias> sets the activity it targets" do
      manifest = """
      <manifest xmlns:android="http://schemas.android.com/apk/res/android">
          <application>
              <activity android:name=".MainActivity" android:exported="true" />
              <activity-alias android:name=".Launcher" android:targetActivity=".MainActivity">
                  <intent-filter>
                      <action android:name="android.intent.action.MAIN"/>
                      <category android:name="android.intent.category.LAUNCHER"/>
                  </intent-filter>
              </activity-alias>
          </application>
      </manifest>
      """

      assert AppOrientation.android_manifest(manifest, :portrait) =~
               ~s(<activity android:name=".MainActivity" android:exported="true" android:screenOrientation="userPortrait" />)
    end

    test "refuses a manifest with no launcher activity" do
      assert_raise Mix.Error, ~r/no activity to set it on/, fn ->
        AppOrientation.android_manifest("<manifest><application/></manifest>", :portrait)
      end
    end
  end

  describe "setting/2" do
    test "orientations covers both platforms; ios_orientations alone still drives iOS only" do
      assert {:ok, :portrait} = AppOrientation.setting([orientations: :portrait], :android)
      assert {:ok, :portrait} = AppOrientation.setting([orientations: :portrait], :ios)
      assert {:ok, :landscape} = AppOrientation.setting([ios_orientations: :landscape], :ios)
      assert {:ok, nil} = AppOrientation.setting([ios_orientations: :landscape], :android)

      assert {:ok, :all} =
               AppOrientation.setting([orientations: :all, ios_orientations: :all], :ios)
    end

    test "refuses a bad value, and the two keys disagreeing" do
      assert {:error, msg} = AppOrientation.setting([orientations: :up], :android)
      assert msg =~ "orientations must be"

      assert {:error, msg} =
               AppOrientation.setting([orientations: :portrait, ios_orientations: :all], :android)

      assert msg =~ "remove ios_orientations"
    end

    test "the iOS plist follows orientations" do
      assert "Add :UISupportedInterfaceOrientations:0 string UIInterfaceOrientationPortrait" in IosLayoutPlist.plist_commands(
               orientations: :portrait
             )
    end
  end

  describe "apply_android_manifest!/2" do
    @describetag :tmp_dir

    test "writes the project manifest when set, and leaves it untouched when unset", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "AndroidManifest.xml")
      File.write!(path, @manifest)
      %{mtime: before} = File.stat!(path)

      assert :ok = AppOrientation.apply_android_manifest!(path, [])
      assert %{mtime: ^before} = File.stat!(path)

      assert :ok = AppOrientation.apply_android_manifest!(path, orientations: :landscape)
      assert main_orientation(File.read!(path)) == "userLandscape"
    end

    test "a set orientation needs the manifest", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/can't be read/, fn ->
        AppOrientation.apply_android_manifest!(Path.join(dir, "missing.xml"), orientations: :all)
      end
    end
  end
end
