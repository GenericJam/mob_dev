defmodule MobDev.EmulatorsTest do
  use ExUnit.Case, async: true

  alias MobDev.Emulators

  # ── parse_simctl_json/1 — pure parser, no shell ─────────────────────────────

  describe "parse_simctl_json/1" do
    @sample_json """
    {
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
          {
            "name": "iPhone 17",
            "udid": "78354490-EF38-44D7-A437-DD941C20524D",
            "state": "Booted",
            "isAvailable": true
          },
          {
            "name": "iPhone Air",
            "udid": "02628F8F-770E-4140-8CA9-9DBD9B7B8C65",
            "state": "Shutdown",
            "isAvailable": true
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-11-0": [
          {
            "name": "Apple Watch SE 3 (40mm)",
            "udid": "E98F35F5-1234-5678-9ABC-DEF012345678",
            "state": "Shutdown",
            "isAvailable": true
          }
        ]
      }
    }
    """

    test "extracts each sim with name + udid + booted state" do
      sims = Emulators.parse_simctl_json(@sample_json)

      assert [_, _, _] = sims

      booted = Enum.find(sims, & &1.running)
      assert booted.name == "iPhone 17"
      assert booted.id == "78354490-EF38-44D7-A437-DD941C20524D"
      assert booted.platform == :ios
    end

    test "pretty-prints runtime as 'iOS 26.4'" do
      sims = Emulators.parse_simctl_json(@sample_json)
      assert Enum.find(sims, &(&1.name == "iPhone 17")).runtime == "iOS 26.4"
    end

    test "handles non-iOS runtimes (watchOS) without breaking" do
      sims = Emulators.parse_simctl_json(@sample_json)
      watch = Enum.find(sims, &String.contains?(&1.name, "Watch"))
      assert watch.runtime == "watchOS 11.0"
      assert watch.platform == :ios
    end

    test "skips entries marked isAvailable: false" do
      json = """
      {
        "devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
            {
              "name": "iPhone (deprecated runtime)",
              "udid": "DEADBEEF-1234-5678-9ABC-DEF012345678",
              "state": "Shutdown",
              "isAvailable": false
            }
          ]
        }
      }
      """

      assert Emulators.parse_simctl_json(json) == []
    end

    test "returns [] for malformed JSON instead of raising" do
      assert Emulators.parse_simctl_json("not json at all") == []
      assert Emulators.parse_simctl_json("") == []
    end

    test "returns [] for valid JSON missing the 'devices' key" do
      assert Emulators.parse_simctl_json(~s({"foo": "bar"})) == []
    end

    test "returns [] for empty devices map" do
      assert Emulators.parse_simctl_json(~s({"devices": {}})) == []
    end

    test "preserves UDID exactly (used by simctl boot/shutdown)" do
      json = """
      {
        "devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
            {"name": "X", "udid": "78354490-EF38-44D7-A437-DD941C20524D",
             "state": "Shutdown", "isAvailable": true}
          ]
        }
      }
      """

      [sim] = Emulators.parse_simctl_json(json)
      assert sim.id == "78354490-EF38-44D7-A437-DD941C20524D"
      assert sim.serial == sim.id, "serial and id should match for sims"
    end

    test "treats missing isAvailable as available (defaults to true)" do
      # Older simctl output didn't include isAvailable. Our parser must
      # default to true so we don't silently drop sims on older Xcodes.
      json = """
      {
        "devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
            {"name": "OldSchool", "udid": "78354490-EF38-44D7-A437-DD941C20524D",
             "state": "Shutdown"}
          ]
        }
      }
      """

      assert [%Emulators{name: "OldSchool"}] = Emulators.parse_simctl_json(json)
    end

    test "leaves non-standard runtime ids unparsed rather than crashing" do
      # If Apple ever changes the runtime id format, fall back to the raw
      # string so listing still works (just with an uglier label).
      json = """
      {
        "devices": {
          "weird.runtime.identifier": [
            {"name": "Y", "udid": "78354490-EF38-44D7-A437-DD941C20524D",
             "state": "Shutdown", "isAvailable": true}
          ]
        }
      }
      """

      [sim] = Emulators.parse_simctl_json(json)
      assert sim.runtime == "weird.runtime.identifier"
    end

    test "uses Booted state to set running flag" do
      json = """
      {
        "devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
            {"name": "A", "udid": "AAAAAAAA-1111-1111-1111-111111111111", "state": "Booted", "isAvailable": true},
            {"name": "B", "udid": "BBBBBBBB-2222-2222-2222-222222222222", "state": "Shutdown", "isAvailable": true},
            {"name": "C", "udid": "CCCCCCCC-3333-3333-3333-333333333333", "state": "Booting", "isAvailable": true}
          ]
        }
      }
      """

      sims = Emulators.parse_simctl_json(json)
      states = Map.new(sims, fn s -> {s.name, s.running} end)

      assert states["A"] == true
      assert states["B"] == false
      assert states["C"] == false
    end
  end

  # ── create_plan/3 — which preset, which image, or why not ───────────────────

  describe "create_plan/3" do
    defp env,
      do: %{
        sdk: "/sdk",
        abi: "arm64-v8a",
        sdkmanager: "/sdk/cmdline-tools/latest/bin/sdkmanager",
        existing: ["Pixel_8_API_34"],
        devices: [
          "foldable_1_1",
          "foldable_4_3",
          "pixel_fold",
          "pixel_9_pro_fold",
          "medium_tablet"
        ],
        image_installed?: &(&1 == "/sdk/system-images/android-36/google_apis/arm64-v8a")
      }

    test "builds the avdmanager arguments for an installed image" do
      assert {:ok, plan} = Emulators.create_plan("foldable-1-1", [], env())

      assert plan.name == "Mob_Foldable_1_1_API_36"
      assert plan.package == "system-images;android-36;google_apis;arm64-v8a"

      assert plan.args ==
               ~w(create avd -n Mob_Foldable_1_1_API_36 -k system-images;android-36;google_apis;arm64-v8a -d foldable_1_1)
    end

    test "every preset maps to its own avdmanager profile" do
      for preset <- Emulators.android_presets() do
        assert {:ok, %{args: args}} = Emulators.create_plan(preset.id, [], env())
        assert List.last(args) == preset.device
      end
    end

    test "--name and --api are honoured" do
      env = %{env() | image_installed?: fn _ -> true end}
      assert {:ok, plan} = Emulators.create_plan("pixel-fold", [name: "My_Fold", api: 35], env)
      assert plan.name == "My_Fold"
      assert plan.package == "system-images;android-35;google_apis;arm64-v8a"
    end

    test "a missing system image names the exact sdkmanager command and creates nothing" do
      assert {:error, message} = Emulators.create_plan("foldable-4-3", [api: 34], env())

      assert message =~
               ~s(/sdk/cmdline-tools/latest/bin/sdkmanager "system-images;android-34;google_apis;arm64-v8a")
    end

    test "a profile the command-line tools don't know asks for newer tools" do
      env = %{env() | devices: ["pixel_fold", "medium_tablet"]}
      assert {:error, message} = Emulators.create_plan("foldable-1-1", [], env)
      assert message =~ ~s(/sdk/cmdline-tools/latest/bin/sdkmanager "cmdline-tools;latest")
    end

    test "refuses to overwrite an existing AVD" do
      assert {:error, message} =
               Emulators.create_plan("pixel-fold", [name: "Pixel_8_API_34"], env())

      assert message =~ "already exists"
    end

    test "an unknown preset lists the known ones" do
      assert {:error, message} = Emulators.create_plan("fold", [], env())
      assert message =~ "foldable-1-1, foldable-4-3, pixel-fold"
    end
  end

  describe "tools_version/1" do
    test "orders command-line tools versions numerically, latest-style names last" do
      paths =
        ~w(/sdk/cmdline-tools/9.0/bin/avdmanager /sdk/cmdline-tools/24.0/bin/avdmanager /sdk/cmdline-tools/old/bin/avdmanager)

      assert Enum.sort_by(paths, &Emulators.tools_version/1, :desc) ==
               ~w(/sdk/cmdline-tools/24.0/bin/avdmanager /sdk/cmdline-tools/9.0/bin/avdmanager /sdk/cmdline-tools/old/bin/avdmanager)
    end
  end

  describe "parse_device_ids/1" do
    test "drops the SDK XML version warning avdmanager prints first" do
      output = """
      Warning: This version only understands SDK XML versions up to 3 but an SDK XML file of version 4 was encountered.
      foldable_1_1
      foldable_4_3
      7.6in Foldable
      """

      assert Emulators.parse_device_ids(output) == [
               "foldable_1_1",
               "foldable_4_3",
               "7.6in Foldable"
             ]
    end
  end

  describe "put_ini_key/3" do
    test "replaces an existing key" do
      assert Emulators.put_ini_key("hw.gpu.enabled=no\nhw.keyboard=no\n", "hw.keyboard", "yes") ==
               "hw.gpu.enabled=no\nhw.keyboard=yes\n"
    end

    test "does not touch keys that only share a prefix" do
      ini = "hw.keyboard.charmap=qwerty2\nhw.keyboard.lid=yes\n"

      assert Emulators.parse_ini(Emulators.put_ini_key(ini, "hw.keyboard", "yes")) == %{
               "hw.keyboard" => "yes",
               "hw.keyboard.charmap" => "qwerty2",
               "hw.keyboard.lid" => "yes"
             }
    end
  end

  # ── find_emulator_binary/1 — path resolution ────────────────────────────────

  describe "find_emulator_binary/1" do
    @tag :integration
    test "returns {:ok, path} when one of the standard locations has an emulator binary" do
      # On a host with Android Studio installed, this should succeed. Skip
      # gracefully when neither default path nor env var is set.
      result = Emulators.find_emulator_binary()

      case result do
        {:ok, path} -> assert String.ends_with?(path, "emulator/emulator")
        {:error, _} -> :ok
      end
    end
  end
end
