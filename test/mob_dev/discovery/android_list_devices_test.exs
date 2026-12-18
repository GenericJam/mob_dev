defmodule MobDev.Discovery.AndroidListDevicesTest do
  @moduledoc """
  `Android.list_devices/0` lists a device whose adb serial contains a space
  (GenericJam/mob_dev#209), and addresses it by the whole serial.

  Runs against a fake `adb` on PATH that prints what adb 1.0.41 printed for a
  tablet connected over wireless debugging (mDNS) on 2026-12-13, serial and
  address changed: `adb devices` puts a tab between the serial and the state,
  `adb devices -l` pads with spaces. It knows the device by its whole serial
  only, as adb does.

  async: false — PATH is process-global.
  """
  use ExUnit.Case, async: false

  alias MobDev.Device
  alias MobDev.Discovery.Android

  @moduletag :tmp_dir

  @serial "adb-R5CW3089HVB-AbCdEf (2)._adb-tls-connect._tcp"

  @fake_adb """
  #!/bin/sh
  serial='#{@serial}'
  if [ "$*" = "devices" ]; then
    printf 'List of devices attached\\n%s\\tdevice\\n\\n' "$serial"
    exit 0
  fi
  if [ "$*" = "devices -l" ]; then
    printf 'List of devices attached\\n%s device product:TAB model:TAB device:TAB transport_id:7\\n\\n' "$serial"
    exit 0
  fi
  if [ "$1" != "-s" ] || [ "$2" != "$serial" ]; then
    echo "adb: device '$2' not found"
    exit 1
  fi
  shift 2
  case "$*" in
    "shell getprop ro.product.model") echo "TAB R7" ;;
    "shell getprop ro.build.version.release") echo 13 ;;
    "shell getprop ro.build.version.sdk") echo 33 ;;
    "shell getprop ro.product.cpu.abi") echo arm64-v8a ;;
    "shell getprop ro.serialno") echo R5CW3089HVB ;;
    "shell ip route get 1.1.1.1") echo "1.1.1.1 via 192.168.1.1 dev wlan0 src 192.168.1.5 uid 2000" ;;
    *) exit 1 ;;
  esac
  """

  setup %{tmp_dir: tmp} do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    adb = Path.join(bin, "adb")
    File.write!(adb, @fake_adb)
    File.chmod!(adb, 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    :ok
  end

  test "a wireless-debugging device is listed under its whole serial, with its details" do
    app = Mix.Project.config()[:app]

    assert [
             %Device{
               platform: :android,
               type: :physical,
               status: :discovered,
               serial: @serial,
               name: "TAB R7",
               version: "Android 13",
               abi: "arm64-v8a",
               sdk_level: 33,
               host_ip: "192.168.1.5",
               node: node
             }
           ] = Android.list_devices()

    assert node == :"#{app}_android_r5cw3089hvb@127.0.0.1"
  end
end
