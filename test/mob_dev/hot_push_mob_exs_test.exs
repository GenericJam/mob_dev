defmodule MobDev.HotPushMobExsTest do
  # File.cd!/2 changes the cwd of the whole VM.
  use ExUnit.Case, async: false

  alias MobDev.{HotPush, OtpRequiredApps}

  @moduletag :tmp_dir

  # Mix.Project.build_path/0 is relative to the cwd: keep it on mob_dev's own
  # _build inside File.cd!/2, so the closures are real.
  setup do
    previous = System.get_env("MIX_BUILD_PATH")
    System.put_env("MIX_BUILD_PATH", Mix.Project.build_path())

    on_exit(fn ->
      if previous,
        do: System.put_env("MIX_BUILD_PATH", previous),
        else: System.delete_env("MIX_BUILD_PATH")
    end)
  end

  test "runtime_lib_names/0 reads exclude_optional_apps from mob.exs", %{tmp_dir: dir} do
    mob_exs = Path.join(dir, "mob.exs")
    File.write!(mob_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: [:ignitor]\n")

    File.cd!(dir, fn ->
      out = ExUnit.CaptureIO.capture_io(fn -> HotPush.runtime_lib_names() end)
      assert out =~ "ignitor is not an optional dependency of any shipped app"
    end)
  end

  test "an edit to mob.exs is seen by the next call in the same process", %{tmp_dir: dir} do
    mob_exs = Path.join(dir, "mob.exs")

    File.cd!(dir, fn ->
      File.write!(mob_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: [:castore]\n")
      assert HotPush.exclude_optional_apps() == ["castore"]
      refute MapSet.member?(HotPush.runtime_lib_names(), "castore")

      # mob.watch and mob.server live across edits.
      File.write!(mob_exs, "import Config\nconfig :mob_dev, exclude_optional_apps: []\n")
      assert HotPush.exclude_optional_apps() == []
      assert MapSet.member?(HotPush.runtime_lib_names(), "castore")
    end)
  end

  describe "OtpRequiredApps.for_project/2" do
    # mint lists castore in optional_applications; excluded in mob.exs.
    setup %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "mob.exs"),
        "import Config\nconfig :mob_dev, exclude_optional_apps: [:castore]\n"
      )

      otp = Path.join(dir, "otp")
      File.mkdir_p!(Path.join(otp, "lib"))
      %{otp: otp}
    end

    test ":ios keeps what the excluded apps need: iOS ships them", %{tmp_dir: dir, otp: otp} do
      File.cd!(dir, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          assert MapSet.member?(OtpRequiredApps.for_project(otp, :ios), "castore")
        end)
      end)
    end

    test ":android applies exclude_optional_apps", %{tmp_dir: dir, otp: otp} do
      File.cd!(dir, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          refute MapSet.member?(OtpRequiredApps.for_project(otp, :android), "castore")
        end)
      end)
    end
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
