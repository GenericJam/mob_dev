defmodule Mix.Tasks.Mob.AdaptivePropertyTest do
  # MOB-639. `mix mob.adaptive`'s argv grammar, for any input: a command or a
  # clear error, never a raise. `resize`'s size spec is in
  # test/mob_dev/adaptive_property_test.exs.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Mix.Tasks.Mob.Adaptive, as: Task

  @switches ~w(--device --with --position --timeout)
  @commands ~w(state fold unfold half-open rotate split unsplit resize keyboard)
  @angles ~w(0 90 180 270 auto)

  # Words of the grammar, switches, values and junk, so generated argv hit
  # every clause as well as everything between them.
  defp word do
    one_of([
      member_of(@commands ++ @switches),
      member_of(
        ~w(0 90 180 270 auto reset left right 600dp 1200x1800 -1 -- --no-device --no-timeout --help -x)
      ),
      member_of([
        "",
        " ",
        "090",
        "+90",
        "90.0",
        "emulator-5554",
        "adb-R5CW (2)._adb-tls-connect._tcp"
      ]),
      map(integer(), &Integer.to_string/1),
      string(:printable, max_length: 10),
      string(:utf8, max_length: 10)
    ])
  end

  defp argv, do: list_of(word(), max_length: 6)

  # Commands that parse, with every switch.
  defp command do
    member_of([
      ["state"],
      ["rotate", "90"],
      ["split", "com.example.app", "--with", "com.android.chrome", "--position", "left"],
      ["resize", "600dp", "--timeout", "5000"],
      ["fold", "--device", "emulator-5554"]
    ])
  end

  defp action?(action)
       when action in [:state, :fold, :unfold, :half_open, :reset_size, :keyboard],
       do: true

  defp action?({:rotate, degrees}), do: degrees in [0, 90, 180, 270, :auto]

  defp action?({verb, package}) when verb in [:split, :unsplit],
    do: is_nil(package) or is_binary(package)

  defp action?({:resize, spec}), do: is_binary(spec)

  property "any argv is a command or an error message, never a raise" do
    check all argv <- argv() do
      case Task.parse_args(argv) do
        {:ok, %{action: action, devices: devices, opts: opts}} ->
          assert action?(action), "not an action: #{inspect(action)}"
          assert Enum.all?(devices, &is_binary/1)
          assert Keyword.keys(opts) -- [:with, :position, :timeout] == []
          assert opts[:position] in [nil, :left, :right]
          assert is_nil(opts[:timeout]) or is_integer(opts[:timeout])

        {:error, message} ->
          assert message != ""
      end
    end
  end

  property "an unknown or negated switch anywhere is an error, never ignored" do
    check all argv <- command(),
              bad <-
                one_of([
                  member_of(Enum.map(@switches, &String.replace(&1, "--", "--no-"))),
                  map(string(:alphanumeric, min_length: 1, max_length: 8), &"--zz#{&1}")
                ]),
              at <- integer(0..length(argv)),
              # Not where a switch would take it as its value.
              at == 0 or Enum.at(argv, at - 1) not in @switches do
      assert {:error, "Unknown option(s): " <> _} = Task.parse_args(List.insert_at(argv, at, bad))
    end
  end

  property "every --device is kept, in order" do
    check all ids <-
                list_of(
                  filter(
                    string(:printable, min_length: 1, max_length: 12),
                    &(not String.starts_with?(&1, "-"))
                  ),
                  max_length: 4
                ) do
      argv = ["state" | Enum.flat_map(ids, &["--device", &1])]
      assert {:ok, %{devices: ^ids}} = Task.parse_args(argv)
    end
  end

  # Exactly as written: `090`, `+90` and `-0` are not angles (MOB-639).
  property "rotate takes the four right angles and auto, as written, and nothing else" do
    check all arg <- one_of([member_of(@angles), word()]) do
      case Task.parse_args(["rotate", arg]) do
        {:ok, %{action: {:rotate, rotation}}} -> assert to_string(rotation) == arg
        {:error, message} -> refute arg in @angles, message
      end
    end
  end

  test "rotate refuses an angle not written as one of the four" do
    for arg <- ["090", "+90", "-0", "90.0", " 90", "450"] do
      assert {:error, "rotate takes 0, 90, 180, 270 or auto" <> _} =
               Mix.Tasks.Mob.Adaptive.parse_args(["rotate", arg])
    end
  end
end
