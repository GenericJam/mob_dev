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

        if Keyword.get(overrides, :writes?, true) do
          File.mkdir_p!(dir)

          File.write!(Path.join(dir, "config.ini"), """
          hw.device.name=#{device || preset_device}
          hw.keyboard=no
          image.sysdir.1=system-images/android-36/google_apis/arm64-v8a/
          """)
        end

        {"", Keyword.get(overrides, :create_status, 0)}

      @avdmanager, ["delete", "avd", "-n", name] ->
        send(test, {:deleted, name})

        unless Keyword.get(overrides, :delete_leaves?, false),
          do: File.rm_rf!(Path.join(home, "#{name}.avd"))

        {"", Keyword.get(overrides, :delete_status, 0)}
    end

    %{
      sdk: "/sdk",
      avdmanager: @avdmanager,
      sdkmanager: "/sdk/cmdline-tools/latest/bin/sdkmanager",
      abi: "arm64-v8a",
      avd_home: home,
      cmd: cmd,
      list_avds:
        Keyword.get(overrides, :list_avds, fn ->
          {:ok, home |> File.ls!() |> Enum.map(&Path.rootname(&1, ".avd"))}
        end),
      image_installed?: fn _ -> true end,
      dir?:
        Keyword.get(overrides, :dir?, fn dir -> String.ends_with?(dir, "data/misc/pixel_fold") end)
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
    refute File.exists?(Path.join(home, "Fold.avd"))
  end

  test "an avdmanager that fails after writing the AVD has it removed too", %{tmp_dir: home} do
    assert {:error, message} =
             Emulators.create_android("pixel-fold",
               name: "Fold",
               deps: deps(home, create_status: 1)
             )

    assert message =~ "avdmanager create avd failed"
    assert message =~ "removed the partly created AVD Fold"
    refute File.exists?(Path.join(home, "Fold.avd"))
  end

  test "a delete that leaves the AVD is not reported as a removal", %{tmp_dir: home} do
    deps = deps(home, device: "pixel_9", delete_leaves?: true)
    assert {:error, message} = Emulators.create_android("pixel-fold", name: "Fold", deps: deps)
    assert message =~ "`#{@avdmanager} delete avd -n Fold`"
    refute message =~ "removed"
  end

  test "an avdmanager that fails before writing anything leaves nothing to clean up",
       %{tmp_dir: home} do
    deps = deps(home, create_status: 1, writes?: false)
    assert {:error, message} = Emulators.create_android("pixel-fold", name: "Fold", deps: deps)
    assert message =~ "avdmanager create avd failed"
    refute message =~ "partly created"
    refute_received {:deleted, _}
  end

  test "an existing AVD is never touched", %{tmp_dir: home} do
    File.mkdir_p!(Path.join(home, "Fold.avd"))

    assert {:error, "An AVD named Fold already exists" <> _} =
             Emulators.create_android("pixel-fold", name: "Fold", deps: deps(home))

    refute_received {:created, _}
  end

  test "a leftover AVD folder without an .ini is refused, not blamed on this call",
       %{tmp_dir: home} do
    leftover = Path.join(home, "Fold.avd")
    File.mkdir_p!(leftover)
    deps = deps(home, list_avds: fn -> {:ok, []} end, dir?: &File.dir?/1)

    assert {:error, message} = Emulators.create_android("pixel-fold", name: "Fold", deps: deps)
    assert message =~ "An AVD named Fold already exists (#{leftover})"
    refute_received {:created, _}
    refute_received {:deleted, _}
    assert File.dir?(leftover)
  end
end
