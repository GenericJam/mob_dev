defmodule MobDev.HotPushMobExsTest do
  # File.cd!/2 changes the cwd of the whole VM.
  use ExUnit.Case, async: false

  alias MobDev.HotPush

  @moduletag :tmp_dir

  test "runtime_lib_names/0 reads exclude_optional_apps from mob.exs once", %{tmp_dir: dir} do
    mob_exs = Path.join(dir, "mob.exs")
    File.write!(mob_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: [:ignitor]\n")

    File.cd!(dir, fn ->
      out = ExUnit.CaptureIO.capture_io(fn -> HotPush.runtime_lib_names() end)
      assert out =~ "ignitor is not an optional dependency of any shipped app"

      # Read once per process: a later, broken value is not seen.
      File.write!(mob_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: :oops\n")
      HotPush.runtime_lib_names()
    end)
  end

  test "a bad value in mob.exs raises", %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, "mob.exs"),
      "import Config\nconfig :mob_dev, exclude_optional_apps: :igniter\n"
    )

    File.cd!(dir, fn ->
      assert_raise Mix.Error, ~r/exclude_optional_apps must be a list/, fn ->
        HotPush.runtime_lib_names()
      end
    end)
  end
end
