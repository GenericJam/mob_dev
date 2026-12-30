defmodule MobDev.TargetSdkTest do
  use ExUnit.Case, async: true

  alias MobDev.TargetSdk

  @moduletag :tmp_dir

  defp app(root, rel \\ "android/app/build.gradle", content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    root
  end

  describe "read/1" do
    test "reads every literal spelling Groovy and Kotlin DSL allow", %{tmp_dir: root} do
      for {line, rel} <- [
            {"targetSdk 35", "android/app/build.gradle"},
            {"targetSdk = 35", "android/app/build.gradle"},
            {"targetSdkVersion 35", "android/app/build.gradle"},
            {"targetSdk(35)", "android/app/build.gradle"},
            {"targetSdk = 35", "android/app/build.gradle.kts"}
          ] do
        dir = Path.join(root, "#{System.unique_integer([:positive])}")
        app(dir, rel, "android {\n    defaultConfig {\n        #{line}\n    }\n}\n")
        assert TargetSdk.read(dir) == {rel, 35}, line
      end
    end

    test "takes the lowest of several (flavors) and ignores comments", %{tmp_dir: root} do
      app(root, """
      android {
          defaultConfig {
              targetSdk 37
          }
          // targetSdk 30 was the old value
          productFlavors {
              legacy {
                  targetSdk = 36
              }
          }
      }
      """)

      assert TargetSdk.read(root) == {"android/app/build.gradle", 36}
    end

    test "ignores an old value kept in a block comment", %{tmp_dir: root} do
      app(root, """
      android {
          defaultConfig {
              /* before MOB-619:
              targetSdk 35
              */ targetSdk 37
              /* targetSdk 34 */
          }
      }
      """)

      assert TargetSdk.read(root) == {"android/app/build.gradle", 37}
    end

    test "does not guess a non-literal value", %{tmp_dir: root} do
      app(
        root,
        "android { defaultConfig {\n targetSdk libs.versions.target.get().toInteger()\n} }\n"
      )

      assert TargetSdk.read(root) == nil
    end

    test "is nil without an Android app", %{tmp_dir: root} do
      assert TargetSdk.read(root) == nil
    end
  end

  describe "check/2" do
    test "an app on the old template's 35 is below Play's requirement since 2026-08-31",
         %{tmp_dir: root} do
      app(root, "        targetSdk 35\n")

      assert {:below, "android/app/build.gradle", 35, %{level: 36, since: ~D[2026-08-31]}} =
               TargetSdk.check(root, ~D[2026-12-30])

      assert {:meets, _, 35, %{level: 36}} = TargetSdk.check(root, ~D[2026-08-30])
    end

    test "36 meets today's requirement and is told about 37", %{tmp_dir: root} do
      app(root, "        targetSdk 36\n")

      assert {:meets, _, 36, %{level: 37, since: ~D[2027-08-31]}} =
               TargetSdk.check(root, ~D[2026-12-30])

      assert {:below, _, 36, %{level: 37}} = TargetSdk.check(root, ~D[2027-08-31])
    end

    test "37 meets every announced requirement", %{tmp_dir: root} do
      app(root, "        targetSdk 37\n")
      assert {:meets, _, 37, nil} = TargetSdk.check(root, ~D[2026-12-30])
      assert {:meets, _, 37, nil} = TargetSdk.check(root, ~D[2028-01-01])
    end
  end
end
