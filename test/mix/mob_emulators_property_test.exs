defmodule Mix.Tasks.Mob.EmulatorsPropertyTest do
  # MOB-639. `mix mob.emulators`'s argv, for any input: one action with only
  # the options it reads, or a clear error, never a raise (parse_args/1's
  # contract: unknown options, bad values, negated switches, stray arguments,
  # two actions and an option the action does not read are errors).
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Mix.Tasks.Mob.Emulators

  @booleans ~w(list start stop android ios all presets)
  @strings ~w(id create name api tag)
  @actions [:create, :presets, :start, :stop, :list]
  @action_options %{
    list: [:list, :android, :ios],
    presets: [:presets],
    start: [:start, :id],
    stop: [:stop, :id, :all, :android, :ios],
    create: [:create, :name, :api, :tag]
  }

  defp switch, do: member_of(Enum.map(@booleans ++ @strings, &"--#{&1}"))

  defp word do
    one_of([
      switch(),
      member_of(Enum.map(@booleans, &"--no-#{&1}")),
      member_of(~w(pixel-fold foldable-1-1 36 37.0 3.6.1 emulator-5554 --bogus -x --)),
      member_of(["", " ", "36\n", "٣٦", "Pixel 8 API 34"]),
      string(:printable, max_length: 10),
      string(:utf8, max_length: 10)
    ])
  end

  defp argv, do: list_of(word(), max_length: 6)

  # An API level as `avdmanager` takes it: ASCII digits, optionally `.` and
  # more digits.
  defp api_level?(api) do
    case String.split(api, ".") do
      [major] -> ascii_digits?(major)
      [major, minor] -> ascii_digits?(major) and ascii_digits?(minor)
      _ -> false
    end
  end

  defp ascii_digits?(s), do: s != "" and s |> String.to_charlist() |> Enum.all?(&(&1 in ?0..?9))

  property "any argv is one action with only the options it reads, or an error message, never a raise" do
    check all argv <- argv() do
      case Emulators.parse_args(argv) do
        {:ok, action, opts} ->
          assert action in @actions
          assert Keyword.keys(opts) -- Map.fetch!(@action_options, action) == []
          assert Enum.filter(@actions, &Keyword.has_key?(opts, &1)) in [[], [action]]
          refute Enum.any?(opts, fn {_key, value} -> value == false end)
          refute action == :stop and Keyword.has_key?(opts, :id) and Keyword.has_key?(opts, :all)
          assert is_nil(opts[:api]) or api_level?(opts[:api])

        {:error, message} ->
          assert message != ""
      end
    end
  end

  # Commands that parse, between them using every boolean switch.
  defp command do
    member_of([
      ["--list", "--android", "--ios"],
      ["--presets"],
      ["--start", "--id", "Pixel_8_API_34"],
      ["--stop", "--all"],
      ["--stop", "--id", "emulator-5554", "--android"],
      ["--create", "pixel-fold", "--api", "36"]
    ])
  end

  property "a negated switch anywhere is an error, so --no-stop never stops anything" do
    check all argv <- one_of([command(), argv()]),
              negated <- member_of(Enum.flat_map(@booleans, &["--no-#{&1}", "--#{&1}=false"])),
              at <- integer(0..length(argv)),
              # Not where a string switch would take it as its value.
              at == 0 or Enum.at(argv, at - 1) not in Enum.map(@strings, &"--#{&1}") do
      assert {:error, _} = Emulators.parse_args(List.insert_at(argv, at, negated))
    end
  end

  # The property's shrunk case: the later `--ios` overwrote the `ios: false`
  # OptionParser made of `--no-ios`, so the negation was ignored.
  test "a negated switch is an error even when the switch follows it" do
    assert {:error, "Invalid option(s): --no-ios"} = Emulators.parse_args(["--no-ios", "--ios"])

    assert {:error, "Invalid option(s): --no-stop"} =
             Emulators.parse_args(~w(--no-stop --stop --all))

    assert {:error, "Invalid option(s): --stop=false"} =
             Emulators.parse_args(~w(--stop=false --stop --all))
  end

  # The property's shrunk case: `$` matches before a trailing newline.
  test "an API level with a trailing newline is not one" do
    assert {:error, "Invalid option(s): --api 36\n" <> _} =
             Emulators.parse_args(["--create", "pixel-fold", "--api", "36\n"])
  end

  property "--api takes an API level (36, 37.0) and nothing else" do
    check all api <-
                one_of([
                  map(integer(0..99), &Integer.to_string/1),
                  map({integer(0..99), integer(0..9)}, fn {a, b} -> "#{a}.#{b}" end),
                  # An API level with a stray character either side.
                  map(
                    {member_of(["", " ", "\n", "x", "."]), member_of(["36", "37.0", "3.6.1"]),
                     member_of(["", " ", "\n", "\n\n", "x", ".", "\t"])},
                    fn {before, level, after_} -> before <> level <> after_ end
                  ),
                  map(
                    list_of(member_of(~c"0123456789.\n x"), min_length: 1, max_length: 5),
                    &List.to_string/1
                  ),
                  filter(
                    string(:utf8, min_length: 1, max_length: 5),
                    &(not String.starts_with?(&1, "-"))
                  )
                ]) do
      case Emulators.parse_args(["--create", "pixel-fold", "--api", api]) do
        {:ok, :create, opts} -> assert api_level?(opts[:api]), "accepted --api #{inspect(api)}"
        {:error, _} -> refute api_level?(api), "rejected --api #{inspect(api)}"
      end
    end
  end
end
