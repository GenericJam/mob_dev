defmodule MobDev.PathsTest do
  use ExUnit.Case, async: false

  alias MobDev.Paths

  setup do
    # Each test runs in its own tmp project dir so build.sh detection is
    # deterministic and parallelisable.
    tmp =
      Path.join(System.tmp_dir!(), "mob_paths_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(tmp, "ios"))

    on_exit(fn ->
      File.rm_rf!(tmp)
      System.delete_env("MOB_SIM_RUNTIME_DIR")
    end)

    {:ok, project: tmp}
  end

  describe "default_runtime_dir/0" do
    test "is under ~/.mob/runtime/ios-sim" do
      assert Paths.default_runtime_dir() ==
               Path.join([System.user_home!(), ".mob", "runtime", "ios-sim"])
    end
  end

  describe "legacy_tmp_path/0" do
    test "is /tmp/otp-ios-sim" do
      assert Paths.legacy_tmp_path() == "/tmp/otp-ios-sim"
    end
  end

  describe "build_sh_aware?/1" do
    test "false when build.sh is missing", %{project: project} do
      refute Paths.build_sh_aware?(project)
    end

    test "false when build.sh exists but doesn't reference the env var", %{project: project} do
      File.write!(Path.join([project, "ios", "build.sh"]), "echo /tmp/otp-ios-sim\n")
      refute Paths.build_sh_aware?(project)
    end

    test "true when build.sh contains MOB_SIM_RUNTIME_DIR", %{project: project} do
      File.write!(
        Path.join([project, "ios", "build.sh"]),
        "RUNTIME_DIR=\"${MOB_SIM_RUNTIME_DIR:-$HOME/.mob/runtime/ios-sim}\"\n"
      )

      assert Paths.build_sh_aware?(project)
    end
  end

  describe "sim_runtime_dir/1" do
    test "MOB_SIM_RUNTIME_DIR env wins over everything", %{project: project} do
      System.put_env("MOB_SIM_RUNTIME_DIR", "/somewhere/else")

      try do
        # Even with a build.sh-aware project, the env var wins.
        File.write!(Path.join([project, "ios", "build.sh"]), "MOB_SIM_RUNTIME_DIR\n")
        assert Paths.sim_runtime_dir(project_dir: project) == "/somewhere/else"
      after
        System.delete_env("MOB_SIM_RUNTIME_DIR")
      end
    end

    test "new default when build.sh is aware", %{project: project} do
      System.delete_env("MOB_SIM_RUNTIME_DIR")
      File.write!(Path.join([project, "ios", "build.sh"]), "MOB_SIM_RUNTIME_DIR\n")
      assert Paths.sim_runtime_dir(project_dir: project) == Paths.default_runtime_dir()
    end

    test "legacy /tmp when build.sh is missing or unaware", %{project: project} do
      System.delete_env("MOB_SIM_RUNTIME_DIR")
      assert Paths.sim_runtime_dir(project_dir: project) == Paths.legacy_tmp_path()

      # Now create an unaware build.sh — still legacy.
      File.write!(Path.join([project, "ios", "build.sh"]), "echo old\n")
      assert Paths.sim_runtime_dir(project_dir: project) == Paths.legacy_tmp_path()
    end

    test "new default for zig-based iOS projects (ios/build.zig, no build.sh)",
         %{project: project} do
      System.delete_env("MOB_SIM_RUNTIME_DIR")
      File.write!(Path.join([project, "ios", "build.zig"]), "// zig build\n")
      assert Paths.sim_runtime_dir(project_dir: project) == Paths.default_runtime_dir()
    end
  end

  describe "cache_root/0" do
    setup do
      prev = System.get_env("MOB_CACHE_DIR")

      on_exit(fn ->
        if prev,
          do: System.put_env("MOB_CACHE_DIR", prev),
          else: System.delete_env("MOB_CACHE_DIR")
      end)

      :ok
    end

    test "honours MOB_CACHE_DIR, expanded" do
      tmp = System.tmp_dir!()
      System.put_env("MOB_CACHE_DIR", Path.join([tmp, "mob_cache", "..", "mob_cache2"]))
      assert Paths.cache_root() == Path.expand(Path.join(tmp, "mob_cache2"))
    end

    test "falls back to ~/.mob/cache when MOB_CACHE_DIR is unset or empty" do
      System.put_env("MOB_CACHE_DIR", "")
      assert Paths.cache_root() == Path.join([System.user_home!(), ".mob", "cache"])
    end
  end

  describe "normalize_dir/2 on Windows (GenericJam/mob#306)" do
    test "backslash separators become forward slashes so Path.wildcard can glob under them" do
      tmp = Path.join(System.tmp_dir!(), "mob_win_cache_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([tmp, "otp-android-x", "erts-17.1.1"]))
      on_exit(fn -> File.rm_rf!(tmp) end)

      windows_style = String.replace(tmp, "/", "\\")
      root = Paths.normalize_dir(windows_style, {:win32, :nt})

      refute root =~ "\\"
      assert [erts] = Path.wildcard(Path.join([root, "otp-android-x", "erts-*"]))
      assert Path.basename(erts) == "erts-17.1.1"
      # The unnormalised path globs nothing — the bug the reporter hit.
      assert Path.wildcard(Path.join([windows_style, "otp-android-x", "erts-*"])) == []
    end
  end
end
