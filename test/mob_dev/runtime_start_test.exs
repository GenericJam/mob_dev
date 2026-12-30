defmodule MobDev.RuntimeStartTest do
  use ExUnit.Case, async: true

  alias MobDev.RuntimeStart

  @moduletag :tmp_dir

  @main_activity "android/app/src/main/java/com/example/my_app/MainActivity.kt"

  defp write(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp mob(root, header) do
    mob_dir = Path.join(root, "mob")
    write(mob_dir, "android/jni/mob_beam.h", header)
    mob_dir
  end

  defp app(root, main_activity) do
    project = Path.join(root, "app")
    write(project, @main_activity, main_activity)
    project
  end

  @new_mob "void mob_init_runtime(JNIEnv *env, jobject context);\n"
  @old_mob "void mob_init_bridge(JNIEnv *env, jobject activity);\n"
  @old_activity """
  class MainActivity : ComponentActivity() {
      external fun nativeStartBeam()
      override fun onCreate(savedInstanceState: Bundle?) {
          io.mob.plugin.MobPluginBootstrap.registerAll(this)
          Thread({ nativeStartBeam() }, "beam-main").start()
      }
  }
  """
  @new_activity """
  class MainActivity : ComponentActivity() {
      override fun onCreate(savedInstanceState: Bundle?) {
          io.mob.plugin.MobRuntime.attachActivity(this)
          io.mob.plugin.MobRuntime.ensureStarted(this, intent)
      }
  }
  """

  test "an activity that starts the BEAM itself, on a mob that starts it per process, is named",
       %{tmp_dir: dir} do
    assert RuntimeStart.check(app(dir, @old_activity), mob(dir, @new_mob)) ==
             {:missing, [@main_activity]}
  end

  test "an activity that starts through MobRuntime passes", %{tmp_dir: dir} do
    assert RuntimeStart.check(app(dir, @new_activity), mob(dir, @new_mob)) == :ok
  end

  test "an older mob, which has no MobRuntime to move to, is never asked for it",
       %{tmp_dir: dir} do
    project = app(dir, @old_activity)
    assert RuntimeStart.check(project, mob(dir, @old_mob)) == :ok
    assert RuntimeStart.check(project, nil) == :ok
  end

  test "an iOS-only project has nothing to check", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "ios_app/ios"))
    assert RuntimeStart.check(Path.join(dir, "ios_app"), mob(dir, @new_mob)) == :ok
  end
end
