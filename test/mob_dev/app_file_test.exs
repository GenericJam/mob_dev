defmodule MobDev.AppFileTest do
  use ExUnit.Case, async: false

  alias MobDev.AppFile

  describe "dep_version/1" do
    @describetag :tmp_dir

    test "falls back to the .app file under Mix.Project.build_path/0", %{tmp_dir: dir} do
      build_path = Path.join(dir, "prod_build")
      app_file = Path.join([build_path, "lib", "wiring_dep", "ebin", "wiring_dep.app"])
      File.mkdir_p!(Path.dirname(app_file))
      File.write!(app_file, ~s|{application,wiring_dep,[{vsn,"1.2.3"}]}.|)

      previous = System.get_env("MIX_BUILD_PATH")
      System.put_env("MIX_BUILD_PATH", build_path)
      on_exit(fn -> restore_env("MIX_BUILD_PATH", previous) end)

      assert AppFile.dep_version(:wiring_dep) == "1.2.3"
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
