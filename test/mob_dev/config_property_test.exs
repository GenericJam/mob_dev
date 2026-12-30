defmodule MobDev.ConfigPropertyTest do
  # MOB-639. MobDev.Config's contracts for any input.
  #
  # async: false — bundle_prefix/0 reads MOB_BUNDLE_PREFIX from the OS env.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias MobDev.Config

  @tag :tmp_dir
  property "load_mob_config/1 reads back the mob_dev section mob.exs sets, unicode included", %{
    tmp_dir: dir
  } do
    value =
      one_of([
        string(:utf8, max_length: 16),
        integer(),
        boolean(),
        member_of([:ios, :android, nil]),
        list_of(member_of([:ios, :android, :windows]), max_length: 3)
      ])

    check all config <-
                uniq_list_of(tuple({atom(:alphanumeric), value}),
                  uniq_fun: &elem(&1, 0),
                  max_length: 5
                ),
              other <- list_of(tuple({atom(:alphanumeric), value}), max_length: 2) do
      File.write!(Path.join(dir, "mob.exs"), """
      import Config
      config :mob_dev, #{inspect(config)}
      config :some_other_app, #{inspect(other)}
      """)

      assert Config.load_mob_config(dir) == config
    end
  end

  test "load_mob_config/1 without a mob.exs is []" do
    assert Config.load_mob_config(Path.join(System.tmp_dir!(), "no_such_mob_project")) == []
  end

  property "parse_platforms/1 gives the known platforms the value names, in order, or both when it names none" do
    check all value <-
                one_of([
                  list_of(one_of([member_of([:ios, :android, :windows, "ios", nil]), term()]),
                    max_length: 5
                  ),
                  term()
                ]) do
      platforms = Config.parse_platforms(value)

      named =
        if is_list(value),
          do: MapSet.intersection(MapSet.new(value), MapSet.new([:ios, :android])),
          else: MapSet.new()

      # Never empty, no repeats, always in the order :android, :ios.
      assert [_ | _] = platforms
      assert platforms == Enum.uniq(platforms) and platforms == Enum.sort(platforms)

      # Exactly the platforms named, or both when none is.
      expected = if MapSet.size(named) == 0, do: MapSet.new([:android, :ios]), else: named
      assert MapSet.new(platforms) == expected
    end
  end

  describe "bundle_prefix/0" do
    setup do
      previous = System.get_env("MOB_BUNDLE_PREFIX")

      on_exit(fn ->
        if previous,
          do: System.put_env("MOB_BUNDLE_PREFIX", previous),
          else: System.delete_env("MOB_BUNDLE_PREFIX")
      end)
    end

    property "is MOB_BUNDLE_PREFIX trimmed, or com.example when that leaves nothing, never empty" do
      whitespace =
        map(list_of(member_of([" ", "\t", "\n", "\r", "\u3000"]), max_length: 4), &Enum.join/1)

      check all raw <-
                  one_of([
                    constant(nil),
                    whitespace,
                    map(
                      {whitespace, member_of(["com.acme", "net.you", "çöm.ünï"]), whitespace},
                      fn {a, p, b} -> a <> p <> b end
                    ),
                    filter(string(:utf8, max_length: 12), &(not String.contains?(&1, <<0>>)))
                  ]) do
        if raw,
          do: System.put_env("MOB_BUNDLE_PREFIX", raw),
          else: System.delete_env("MOB_BUNDLE_PREFIX")

        prefix = Config.bundle_prefix()

        assert prefix != ""
        assert prefix == String.trim(prefix)
        trimmed = String.trim(raw || "")
        assert prefix == if(trimmed == "", do: "com.example", else: trimmed)
        # mix mob.adopt's generator reads the same prefix.
        assert MobDev.Adopt.Generator.bundle_prefix() == prefix
      end
    end

    # The property's shrunk case. A whitespace-only value was trimmed to an
    # empty prefix: `<app>` became the bundle id `.<app>`, and
    # `mix mob.uninstall --all-apps` matched every app on the device.
    test "a whitespace-only MOB_BUNDLE_PREFIX is unset" do
      System.put_env("MOB_BUNDLE_PREFIX", " ")
      assert Config.bundle_prefix() == "com.example"
    end
  end
end
