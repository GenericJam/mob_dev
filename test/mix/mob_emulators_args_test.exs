defmodule Mix.Tasks.Mob.EmulatorsArgsTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Mob.Emulators

  test "each action, and list by default" do
    assert {:ok, :list, []} = Emulators.parse_args([])
    assert {:ok, :list, [android: true]} = Emulators.parse_args(["--android"])
    assert {:ok, :presets, _} = Emulators.parse_args(["--presets"])
    assert {:ok, :start, [start: true, id: "X"]} = Emulators.parse_args(~w(--start --id X))

    assert {:ok, :create, opts} = Emulators.parse_args(~w(--create pixel-fold --api 35 --name F))
    assert opts[:create] == "pixel-fold" and opts[:api] == "35" and opts[:name] == "F"
  end

  test "bad values, unknown options and stray arguments are errors" do
    assert {:error, "Invalid option(s): --api banana" <> _} =
             Emulators.parse_args(~w(--create pixel-fold --api banana))

    assert {:ok, :create, [create: "pixel-fold", api: "37.0"]} =
             Emulators.parse_args(~w(--create pixel-fold --api 37.0))

    assert {:error, "Invalid option(s): --bogus"} =
             Emulators.parse_args(~w(--create pixel-fold --bogus))

    assert {:error, "Unexpected argument(s): extra"} = Emulators.parse_args(~w(--list extra))
  end

  test "two actions at once, or an option the action does not read, are errors" do
    assert {:error, "Pick one of --start, --stop."} = Emulators.parse_args(~w(--start --stop))
    assert {:error, "--api do not go with --list."} = Emulators.parse_args(~w(--list --api 35))
    assert {:error, "--id do not go with --list."} = Emulators.parse_args(~w(--id Pixel))
    assert {:error, "--all do not go with --list."} = Emulators.parse_args(~w(--all))

    assert {:error, "--id do not go with --create."} =
             Emulators.parse_args(~w(--create pixel-fold --id Pixel))
  end

  test "a negated action never runs it" do
    assert {:error, "Invalid option(s): --no-stop"} = Emulators.parse_args(~w(--no-stop --all))
    assert {:error, "Invalid option(s): --no-start"} = Emulators.parse_args(~w(--no-start --id X))
    assert {:error, "Invalid option(s): --no-presets"} = Emulators.parse_args(~w(--no-presets))
  end

  test "--stop takes one target" do
    assert {:error, "--stop takes --id or --all, not both."} =
             Emulators.parse_args(~w(--stop --all --id Pixel))

    assert {:ok, :stop, [stop: true, all: true, android: true]} =
             Emulators.parse_args(~w(--stop --all --android))

    assert {:ok, :stop, [stop: true, id: "emulator-5554"]} =
             Emulators.parse_args(~w(--stop --id emulator-5554))
  end
end
