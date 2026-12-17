defmodule Mix.Tasks.Mob.AdaptiveTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Mob.Adaptive

  defp action(argv) do
    {:ok, %{action: action}} = Adaptive.parse_args(argv)
    action
  end

  test "each command parses to its action" do
    assert action(["state"]) == :state
    assert action(["fold"]) == :fold
    assert action(["unfold"]) == :unfold
    assert action(["half-open"]) == :half_open
    assert action(["rotate", "270"]) == {:rotate, 270}
    assert action(["rotate", "auto"]) == {:rotate, :auto}
    assert action(["split"]) == {:split, nil}
    assert action(["split", "com.example.app"]) == {:split, "com.example.app"}
    assert action(["unsplit", "com.example.app"]) == {:unsplit, "com.example.app"}
    assert action(["resize", "600dp"]) == {:resize, "600dp"}
    assert action(["resize", "reset"]) == :reset_size
    assert action(["keyboard"]) == :keyboard
  end

  test "options become MobDev.Adaptive options and device ids" do
    assert {:ok, command} =
             Adaptive.parse_args(
               ~w(split --with com.android.chrome --position left --timeout 5000 --device emulator-5554 --device emulator-5556)
             )

    assert command.devices == ["emulator-5554", "emulator-5556"]
    assert Enum.sort(command.opts) == [position: :left, timeout: 5000, with: "com.android.chrome"]
  end

  test "unset options are left to MobDev.Adaptive's defaults" do
    assert {:ok, %{opts: [], devices: []}} = Adaptive.parse_args(["fold"])
  end

  test "bad input is an error, not a guess" do
    assert {:error, _} = Adaptive.parse_args([])
    assert {:error, _} = Adaptive.parse_args(["rotate", "45"])
    assert {:error, _} = Adaptive.parse_args(["rotate", "90deg"])
    assert {:error, _} = Adaptive.parse_args(["spin"])
    assert {:error, _} = Adaptive.parse_args(["split", "--position", "top"])
    assert {:error, message} = Adaptive.parse_args(["fold", "--bogus"])
    assert message =~ "--bogus"
  end
end
