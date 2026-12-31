defmodule Mix.Tasks.Mob.UninstallBundlePrefixTest do
  @moduledoc """
  `mix mob.uninstall --all-apps --bundle-prefix ""` must refuse before any
  device command: an empty prefix matches every package (MOB-640).

  Runs against fake `adb` and `xcrun` on PATH that record each call.

  async: false — PATH is process-global.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Mob.Uninstall

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    bin = Path.join(tmp, "bin")
    calls = Path.join(tmp, "calls")
    File.mkdir_p!(bin)

    for tool <- ~w(adb xcrun) do
      path = Path.join(bin, tool)
      File.write!(path, "#!/bin/sh\necho \"#{tool} $*\" >> '#{calls}'\n")
      File.chmod!(path, 0o755)
    end

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    {:ok, calls: calls}
  end

  for prefix <- ["", "  "] do
    test "--bundle-prefix #{inspect(prefix)} raises without touching a device", %{calls: calls} do
      assert_raise Mix.Error, ~r/--bundle-prefix is empty/, fn ->
        Uninstall.run([
          "--all-apps",
          "--all-devices",
          "--yes",
          "--bundle-prefix",
          unquote(prefix)
        ])
      end

      refute File.exists?(calls)
    end
  end
end
