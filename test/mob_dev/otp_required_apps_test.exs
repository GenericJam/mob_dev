defmodule MobDev.OtpRequiredAppsTest do
  use ExUnit.Case, async: true

  alias MobDev.OtpRequiredApps

  describe "split_app_dependencies/1" do
    @describetag :tmp_dir

    test "splits applications and included_applications on optional_applications",
         %{tmp_dir: dir} do
      # gettext_sigils' shape: igniter is optional.
      path = Path.join(dir, "gettext_sigils.app")

      File.write!(path, """
      {application,gettext_sigils,
                   [{applications,[kernel,stdlib,elixir,gettext,igniter]},
                    {optional_applications,[igniter]},
                    {included_applications,[inc]},
                    {vsn,"0.5.0"}]}.
      """)

      assert OtpRequiredApps.split_app_dependencies(path) ==
               {~w(kernel stdlib elixir gettext inc), ~w(igniter)}
    end

    test "is {[], []} for an unreadable file", %{tmp_dir: dir} do
      assert OtpRequiredApps.split_app_dependencies(Path.join(dir, "missing.app")) == {[], []}
    end
  end
end
