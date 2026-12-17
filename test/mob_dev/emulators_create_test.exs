defmodule MobDev.EmulatorsCreateTest do
  # create_android/2 end to end against a fake avdmanager and a temporary
  # AVD home: create, configure, verify, and clean up what a failure leaves.
  use ExUnit.Case, async: true

  alias MobDev.Emulators

  @moduletag :tmp_dir

  @avdmanager "/sdk/cmdline-tools/latest/bin/avdmanager"

  # `device` is what the fake avdmanager writes as hw.device.name;
  # `create_status` and `delete_status` its exit statuses.
  defp deps(home, overrides \\ []) do
    test = self()
    device = Keyword.get(overrides, :device)

    cmd = fn
      @avdmanager, ["list", "device", "-c"] ->
        {"Warning: SDK XML version 4\npixel_fold\nfoldable_1_1\n", 0}

      "sh",
      ["-c", _script, @avdmanager, "create", "avd", "-n", name, "-k", _pkg, "-d", preset_device] ->
        send(test, {:created, name})
        dir = Path.join(home, "#{name}.avd")
        File.mkdir_p!(dir)

        File.write!(Path.join(dir, "config.ini"), """
        hw.device.name=#{device || preset_device}
        hw.keyboard=no
        image.sysdir.1=system-images/android-36/google_apis/arm64-v8a/
        """)

        {"", Keyword.get(overrides, :create_status, 0)}

      @avdmanager, ["delete", "avd", "-n", name] ->
        send(test, {:deleted, name})
        {"", Keyword.get(overrides, :delete_status, 0)}
    end

    %{
      sdk: "/sdk",
      avdmanager: @avdmanager,
      sdkmanager: "/sdk/cmdline-tools/latest/bin/sdkmanager",
      abi: "arm64-v8a",
      avd_home: home,
      cmd: cmd,
      list_avds: fn -> {:ok, home |> File.ls!() |> Enum.map(&Path.rootname(&1, ".avd"))} end,
      image_installed?: fn _ -> true end,
      dir?: fn dir -> String.ends_with?(dir, "data/misc/pixel_fold") end
    }
  end

  test "creates, turns on the hardware keyboard, and verifies the AVD", %{tmp_dir: home} do
    assert {:ok, avd} = Emulators.create_android("pixel-fold", name: "Fold", deps: deps(home))

    assert_received {:created, "Fold"}
    refute_received {:deleted, _}
    assert avd.fold_states?
    config = home |> Path.join("Fold.avd/config.ini") |> File.read!() |> Emulators.parse_ini()
    assert config["hw.keyboard"] == "yes"
    assert config["hw.device.name"] == "pixel_fold"
  end

  test "an AVD that does not match the preset is removed again", %{tmp_dir: home} do
    assert {:error, message} =
             Emulators.create_android("pixel-fold",
               name: "Fold",
               deps: deps(home, device: "pixel_9")
             )

    assert message =~ "does not match the preset"
    assert message =~ "removed the partly created AVD Fold"
    assert_received {:deleted, "Fold"}
  end

  test "when removing it fails, the error names the command", %{tmp_dir: home} do
    assert {:error, message} =
             Emulators.create_android("pixel-fold",
               name: "Fold",
               deps: deps(home, device: "pixel_9", delete_status: 1)
             )

    assert message =~ "`#{@avdmanager} delete avd -n Fold`"
  end

  test "an avdmanager failure leaves nothing to clean up", %{tmp_dir: home} do
    assert {:error, "avdmanager create avd failed" <> _} =
             Emulators.create_android("pixel-fold",
               name: "Fold",
               deps: deps(home, create_status: 1)
             )

    refute_received {:deleted, _}
  end

  test "an existing AVD is never touched", %{tmp_dir: home} do
    File.mkdir_p!(Path.join(home, "Fold.avd"))

    assert {:error, "An AVD named Fold already exists" <> _} =
             Emulators.create_android("pixel-fold", name: "Fold", deps: deps(home))

    refute_received {:created, _}
  end
end
