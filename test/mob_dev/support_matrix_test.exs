defmodule MobDev.SupportMatrixTest do
  use ExUnit.Case, async: true

  alias MobDev.{Device, SupportMatrix}

  describe "feature_requirements/1" do
    test ":base returns the universal Mob floor" do
      reqs = SupportMatrix.feature_requirements(:base)
      assert "arm64-v8a" in reqs.android.abis
      assert "x86_64" in reqs.android.abis
      # armv7 included after Moto e empirical verification — Mob's
      # BEAM/erts + libapp.so build and run on armeabi-v7a. The
      # device floor for vanilla apps is much wider than for
      # Pythonx-enabled ones.
      assert "armeabi-v7a" in reqs.android.abis
      assert reqs.android.min_sdk >= 28
      assert "arm64" in reqs.ios.abis
      assert reqs.ios.min_sdk == 17
      assert reqs.ios.reason =~ "17.0"
      refute reqs.ios.reason =~ "x86_64"
    end

    test ":pythonx names Chaquopy as the upstream constraint" do
      reqs = SupportMatrix.feature_requirements(:pythonx)
      assert "arm64-v8a" in reqs.android.abis
      assert "x86_64" in reqs.android.abis
      refute "armeabi-v7a" in reqs.android.abis
      assert reqs.android.reason =~ "Chaquopy"
      # The reason needs to call out the upstream-vendor cause — silent
      # "out of scope" doesn't honor users who lose access.
      assert reqs.android.reason =~ "32-bit"
      assert reqs.ios.min_sdk == 17
    end

    test "unknown feature returns nil" do
      assert SupportMatrix.feature_requirements(:nonexistent_feature) == nil
    end
  end

  describe "enabled_features/1" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "mob_smatrix_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "returns [] for a vanilla project", %{dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), """
      defmodule My.MixProject do
        use Mix.Project
        def project, do: [app: :my_app, version: "0.1.0"]
        def application, do: [extra_applications: []]
        defp deps, do: [{:mob, "~> 0.1"}]
      end
      """)

      assert SupportMatrix.enabled_features(dir) == []
    end

    test "detects :pythonx via the dep entry", %{dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), """
      defmodule My.MixProject do
        use Mix.Project
        defp deps do
          [
            {:mob, "~> 0.1"},
            {:pythonx, "~> 0.4"}
          ]
        end
      end
      """)

      assert SupportMatrix.enabled_features(dir) == [:pythonx]
    end

    test "no mix.exs ⇒ no features (degrades quietly, doesn't raise)", %{dir: dir} do
      assert SupportMatrix.enabled_features(dir) == []
    end
  end

  describe "check_device/2" do
    test "passes for an arm64 phone with the base requirements" do
      device = %Device{
        platform: :android,
        serial: "ZY22K6BSJM",
        name: "moto g power 5G - 2024",
        abi: "arm64-v8a",
        sdk_level: 34
      }

      assert SupportMatrix.check_device(device, []) == :ok
      assert SupportMatrix.check_device(device, [:pythonx]) == :ok
    end

    test "Moto e (armeabi-v7a): vanilla Mob OK, Pythonx blocked" do
      device = %Device{
        platform: :android,
        serial: "10.0.0.82:5555",
        name: "moto e",
        abi: "armeabi-v7a",
        sdk_level: 29
      }

      # Empirical: vanilla Mob (no Pythonx) boots on a Moto e.
      # Verified by deploying Pigeon-without-Pythonx and seeing
      # the BEAM reach all 5 launcher steps before on_start.
      assert SupportMatrix.check_device(device, []) == :ok

      # Pythonx adds a real constraint — Chaquopy doesn't ship
      # 32-bit Python. ONE issue (not two): :base passes, only
      # :pythonx fails.
      assert {:error, [issue]} = SupportMatrix.check_device(device, [:pythonx])
      assert issue.feature == :pythonx
      assert issue.reason =~ "Chaquopy"
      assert issue.reason =~ "armeabi-v7a"
      assert issue.reason =~ "uv is not available"
    end

    test "fails an old Android (SDK 26) on the base SDK floor" do
      device = %Device{
        platform: :android,
        serial: "ancient",
        name: "Old Android",
        abi: "arm64-v8a",
        sdk_level: 26
      }

      assert {:error, [%{feature: :base, reason: reason}]} =
               SupportMatrix.check_device(device, [])

      assert reason =~ "Android API level >= 28"
    end

    test "passes an iOS arm64 device on the base requirement" do
      device = %Device{
        platform: :ios,
        serial: "00008110-001E1C3A34F8401E",
        abi: "arm64",
        sdk_level: 17
      }

      assert SupportMatrix.check_device(device, []) == :ok
      assert SupportMatrix.check_device(device, [:pythonx]) == :ok
    end

    test "fails an iOS 16 device on the base iOS 17.0 deployment target" do
      device = %Device{
        platform: :ios,
        serial: "OLD-IOS-SIM",
        name: "iPhone SE (3rd generation)",
        version: "iOS 16.4",
        sdk_level: 16
      }

      assert {:error, [issue]} = SupportMatrix.check_device(device, [])
      assert issue.feature == :base
      assert issue.reason =~ "requires iOS >= 17; this device runs iOS 16."

      # Pythonx's iOS floor is the base one: one refusal, not two.
      assert {:error, [%{feature: :base}]} = SupportMatrix.check_device(device, [:pythonx])
    end

    test "an old 32-bit Android phone gets the base API refusal and Pythonx's ABI one" do
      device = %Device{platform: :android, serial: "old", abi: "armeabi-v7a", sdk_level: 26}

      assert {:error, [base, pythonx]} = SupportMatrix.check_device(device, [:pythonx])
      assert base.feature == :base
      assert base.reason =~ "requires Android API level >= 28; this device is at API 26."
      refute base.reason =~ "32-bit"
      assert pythonx.feature == :pythonx
      assert pythonx.reason =~ "requires Android arm64-v8a or x86_64; this device is armeabi-v7a."
    end

    test "an ABI outside the base list gets the base refusal and Pythonx's narrower one" do
      device = %Device{platform: :android, serial: "x86-emu", abi: "x86", sdk_level: 30}

      assert {:error, [%{feature: :base} = base, %{feature: :pythonx} = pythonx]} =
               SupportMatrix.check_device(device, [:pythonx])

      assert base.reason =~ "requires Android arm64-v8a or x86_64 or armeabi-v7a"
      assert pythonx.reason =~ "requires Android arm64-v8a or x86_64; this device is x86."
    end

    test "missing abi/sdk on a device skips the check (don't false-positive)" do
      # Older mob_dev installs or LAN-only iOS discovery may produce devices
      # without these fields. Better to silently let those through than to
      # red-light a valid device because discovery didn't report the OS version.
      device = %Device{platform: :android, serial: "old"}
      assert SupportMatrix.check_device(device, [:pythonx]) == :ok

      ios_lan = %Device{platform: :ios, serial: "10.0.0.120"}
      assert SupportMatrix.check_device(ios_lan, []) == :ok
    end
  end

  describe "format_error/1" do
    test "groups issues by device with the device summary as a header" do
      device = %Device{
        platform: :android,
        serial: "10.0.0.82:5555",
        name: "moto e",
        abi: "armeabi-v7a",
        sdk_level: 29,
        type: :physical,
        status: :discovered
      }

      issues = [
        %{
          device: device,
          feature: :pythonx,
          reason: "pythonx requires Android arm64-v8a or x86_64; this device is armeabi-v7a."
        },
        %{
          device: device,
          feature: :base,
          reason: "Mob requires Android arm64-v8a or x86_64; this device is armeabi-v7a."
        }
      ]

      output = SupportMatrix.format_error(issues)
      # One header per device
      assert output |> String.split("\n") |> Enum.count(&String.contains?(&1, "moto e")) == 1
      # Both reasons listed
      assert output =~ "pythonx requires"
      assert output =~ "Mob requires"
    end
  end
end
