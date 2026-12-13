defmodule Mix.Tasks.Mob.DevicesTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Mob.Devices
  alias MobDev.Device

  describe "target_hints/1" do
    test "no device, no hint" do
      assert Devices.target_hints([]) == []
    end

    test "names the first device's ID" do
      usb = %Device{platform: :android, type: :physical, serial: "ZY22CRLMWK"}

      assert Devices.target_hints([usb]) == [
               "",
               "Pass the ID to --device to target a specific device:",
               "  mix mob.deploy --device ZY22CRLMWK",
               "",
               "For an Android battery bench, target the device by serial:",
               "  mix mob.battery_bench_android --no-build --device ZY22CRLMWK"
             ]
    end

    test "an emulator gets no bench hint" do
      emulator = %Device{platform: :android, type: :emulator, serial: "emulator-5554"}

      assert Devices.target_hints([emulator]) == [
               "",
               "Pass the ID to --device to target a specific device:",
               "  mix mob.deploy --device emulator-5554"
             ]
    end

    test "quotes a wireless-debugging serial, which a shell does not take as one word" do
      # GenericJam/mob_dev#209
      serial = "adb-R5CW3089HVB-AbCdEf (2)._adb-tls-connect._tcp"
      wireless = %Device{platform: :android, type: :physical, serial: serial}

      hints = Devices.target_hints([wireless])

      assert ~s|  mix mob.deploy --device "#{serial}"| in hints
      assert ~s|  mix mob.battery_bench_android --no-build --device "#{serial}"| in hints
    end
  end
end
