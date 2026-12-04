defmodule MobDev.InsiderTest do
  use ExUnit.Case, async: true

  alias MobDev.Insider

  @cookie_file "/Users/me/.mob/dist_cookies/ab10"
  @on_path {:on_path, "/usr/local/bin/insider-lab"}

  # `epmd -names` on a Mac with this app on a simulator and an emulator, next
  # to other apps' nodes (one whose name starts with this app's) and the
  # Mac-side session.
  @epmd [
    {"inspike_ios_d134e7bc", 9600},
    {"barslab_android_zy22dp6hfl", 9388},
    {"inspike_android_emulator_5554", 9188},
    {"inspike_extra_ios_d134e7bc", 9601},
    {"inspikes_android", 9100},
    {"mob_dev", 52_000}
  ]

  describe "parse_args/1" do
    test "no arguments is the overview" do
      assert Insider.parse_args([]) ==
               {:ok, %{operation: nil, node: nil, devices: [], rest: []}}
    end

    test "the first argument is the operation and the rest pass through in order" do
      assert {:ok, request} =
               Insider.parse_args(~w(digest --session live-3 --since-mark --human))

      assert request.operation == "digest"
      assert request.rest == ~w(--session live-3 --since-mark --human)
    end

    test "--node and --device are taken from anywhere, in both forms" do
      args = ~w(mark --node a@127.0.0.1 --session live-3 -d emu --device=5554 --label x)

      assert Insider.parse_args(args) ==
               {:ok,
                %{
                  operation: "mark",
                  node: "a@127.0.0.1",
                  devices: ["emu", "5554"],
                  rest: ~w(--session live-3 --label x)
                }}

      assert {:ok, %{node: "b@127.0.0.1", rest: []}} =
               Insider.parse_args(~w(stop --node=b@127.0.0.1))
    end

    test "selectors alone still mean the overview" do
      assert {:ok, %{operation: nil, devices: ["d134"]}} = Insider.parse_args(~w(--device d134))
    end

    test "after -- everything passes through, selectors included" do
      assert {:ok, %{operation: "events", node: nil, devices: [], rest: rest}} =
               Insider.parse_args(~w(events -- --device x --node y))

      assert rest == ~w(--device x --node y)
    end

    test "a flag before the operation is a usage error, not silently dropped" do
      assert {:error, message} = Insider.parse_args(~w(--timeout-ms 10000 capabilities))
      assert message =~ "--timeout-ms comes before the operation"
      assert message =~ "OPERATION [insider-lab args...]"

      assert {:error, _} = Insider.parse_args(~w(--device d134 --load))
    end

    test "selectors before the operation are fine" do
      assert {:ok, %{operation: "capabilities", devices: ["d134"], rest: ["--timeout-ms", "9"]}} =
               Insider.parse_args(~w(-d d134 capabilities --timeout-ms 9))
    end

    test "a selector without a value, or two different nodes, is an error" do
      assert {:error, "--device needs a value"} = Insider.parse_args(~w(start --device))
      assert {:error, "--node needs a value"} = Insider.parse_args(["start", "--node="])
      assert {:error, message} = Insider.parse_args(~w(start --node a@h --node b@h))
      assert message =~ "--node given twice"
    end
  end

  describe "app_nodes/2" do
    test "keeps only this app's iOS and Android nodes, as full names" do
      assert Insider.app_nodes(@epmd, :inspike) == [
               "inspike_android_emulator_5554@127.0.0.1",
               "inspike_ios_d134e7bc@127.0.0.1"
             ]
    end

    test "the bare names a launcher start registers count too" do
      assert Insider.app_nodes([{"inspike_android", 9100}, {"inspike_ios", 9101}], "inspike") ==
               ["inspike_android@127.0.0.1", "inspike_ios@127.0.0.1"]
    end

    test "nothing registered is no nodes" do
      assert Insider.app_nodes([], :inspike) == []
    end

    test "an iOS suffix must be a simulator's (hex, at most 8 chars), as mob.connect reads it" do
      names = [{"inspike_ios_d134e7bc9", 1}, {"inspike_ios_zz", 2}, {"inspike_ios_1a", 3}]
      assert Insider.app_nodes(names, :inspike) == ["inspike_ios_1a@127.0.0.1"]
    end

    test "an app name with regex characters matches only itself" do
      assert Insider.app_nodes([{"my_app_ios", 1}, {"myxapp_ios", 2}], "my.app") == []
    end
  end

  describe "select_node/2" do
    @nodes ["inspike_android_emulator_5554@127.0.0.1", "inspike_ios_d134e7bc@127.0.0.1"]

    defp request(fields), do: Map.merge(%{node: nil, devices: []}, Map.new(fields))

    test "the only running node is chosen without a selector" do
      assert Insider.select_node(request([]), ["a@127.0.0.1"]) == {:ok, "a@127.0.0.1"}
    end

    test "several running nodes need a selector" do
      assert Insider.select_node(request([]), @nodes) == {:error, {:ambiguous, @nodes}}
    end

    test "--device matches an Android serial or a simulator UDID prefix in any case" do
      assert Insider.select_node(request(devices: ["emulator-5554"]), @nodes) ==
               {:ok, "inspike_android_emulator_5554@127.0.0.1"}

      assert Insider.select_node(request(devices: ["D134E7BC"]), @nodes) ==
               {:ok, "inspike_ios_d134e7bc@127.0.0.1"}
    end

    test "--device that matches nothing is no node" do
      assert Insider.select_node(request(devices: ["zz99"]), @nodes) == {:error, :none}
      assert Insider.select_node(request([]), []) == {:error, :none}
    end

    test "--node wins over discovery" do
      assert Insider.select_node(request(node: "x@127.0.0.1"), @nodes) == {:ok, "x@127.0.0.1"}
    end
  end

  describe "command/4" do
    test "puts the target right after the operation" do
      assert Insider.command("start", "n@127.0.0.1", @cookie_file, ~w(--component logger)) ==
               ~w(live start --node n@127.0.0.1 --cookie-file #{@cookie_file} --component logger)
    end

    test "without a node there is no target" do
      assert Insider.command("help", nil, nil, ~w(start)) == ~w(live help start)
    end

    test "reports keeps its subcommand before the target, as insider-lab requires" do
      assert Insider.command("reports", "n@127.0.0.1", @cookie_file, ~w(submit --dry-run)) ==
               ~w(live reports submit --node n@127.0.0.1 --cookie-file #{@cookie_file} --dry-run)

      assert Insider.command("reports", "n@127.0.0.1", @cookie_file, ~w(--session live-3)) ==
               ~w(live reports --node n@127.0.0.1 --cookie-file #{@cookie_file} --session live-3)
    end
  end

  describe "targets_node?/1" do
    defp req(operation, fields \\ []),
      do: Map.merge(%{operation: operation, node: nil, devices: [], rest: []}, Map.new(fields))

    test "help and report never take a target, even with --node" do
      refute Insider.targets_node?(req("help"))
      refute Insider.targets_node?(req("report", node: "a@127.0.0.1"))
    end

    test "reports takes one only when --node or --device names it" do
      refute Insider.targets_node?(req("reports"))
      assert Insider.targets_node?(req("reports", node: "a@127.0.0.1"))
      assert Insider.targets_node?(req("reports", devices: ["d134"]))
    end

    test "every other operation, and the overview, run on a node" do
      assert Insider.targets_node?(req("status"))
      assert Insider.targets_node?(req(nil))
    end
  end

  test "near_misses/2 lists the app-prefixed names app_nodes/2 doesn't take" do
    epmd = [
      {"inspike_ios_agent1", 1},
      {"inspike_android_ZY22-X", 2},
      {"inspike_ios_d134e7bc", 3},
      {"other_ios", 4}
    ]

    assert Insider.near_misses(epmd, :inspike) == [
             "inspike_android_ZY22-X@127.0.0.1",
             "inspike_ios_agent1@127.0.0.1"
           ]
  end

  describe "locate_escript/3" do
    test "PATH first, then Mix's escripts directory, else missing" do
      on_path = fn "insider-lab" -> "/usr/local/bin/insider-lab" end
      off_path = fn _ -> nil end
      installed = &(&1 == "/home/me/.mix/escripts/insider-lab")
      absent = fn _ -> false end

      assert Insider.locate_escript("/home/me/.mix/escripts", on_path, installed) ==
               {:on_path, "/usr/local/bin/insider-lab"}

      assert Insider.locate_escript("/home/me/.mix/escripts", off_path, installed) ==
               {:off_path, "/home/me/.mix/escripts/insider-lab"}

      assert Insider.locate_escript("/home/me/.mix/escripts", off_path, absent) == :missing
    end
  end

  describe "overview/4" do
    test "gives the N line and the core commands for one node" do
      text = Insider.overview(["inspike_ios_d134e7bc@127.0.0.1"], @cookie_file, @on_path, "/x")

      assert text =~
               "N=(--node 'inspike_ios_d134e7bc@127.0.0.1' --cookie-file '#{@cookie_file}')"

      for op <- ~w(capabilities welcome start mark digest events stop) do
        assert text =~ ~s(insider-lab live #{op} "${N[@]}")
      end

      assert text =~ "--load"
      assert text =~ "--since-mark"
      assert text =~ "mix mob.insider capabilities --load"
      refute text =~ "Set N to the line"
      refute text =~ "escript.install"
      refute text =~ "export PATH"
      assert text =~ "The app needs no dependency or config"
      assert text =~ "`mix mob.release` builds as production"
      refute text =~ "config_env()"
    end

    test "lists an N line per node when several run" do
      text = Insider.overview(["a@127.0.0.1", "b@127.0.0.1"], @cookie_file, @on_path, "/x")

      assert text =~ "N=(--node 'a@127.0.0.1'"
      assert text =~ "N=(--node 'b@127.0.0.1'"
      assert text =~ "Set N to the line"
    end

    test "adds the install steps when insider-lab is not installed" do
      text = Insider.overview(["a@127.0.0.1"], @cookie_file, :missing, "/home/me/.mix/escripts")

      assert text =~ "mix escript.install hex insider_lab"
      assert text =~ ~s(export PATH="/home/me/.mix/escripts:$PATH")
    end

    test "only the PATH step when it is installed but not on PATH" do
      escript = {:off_path, "/home/me/.mix/escripts/insider-lab"}
      text = Insider.overview(["a@127.0.0.1"], @cookie_file, escript, "/home/me/.mix/escripts")

      assert text =~ "/home/me/.mix/escripts/insider-lab is installed but not on PATH"
      assert text =~ ~s(export PATH="/home/me/.mix/escripts:$PATH")
      refute text =~ "escript.install"
    end

    test "quotes a path with a space or a quote as one shell word" do
      text = Insider.overview(["a@127.0.0.1"], "/Users/Jo O'Neil/c", @on_path, "/x")
      assert text =~ ~S(--cookie-file '/Users/Jo O'\''Neil/c')
    end
  end

  test "missing_escript_message/1 says how to install and where PATH must point" do
    message = Insider.missing_escript_message("/home/me/.mix/escripts")

    assert message =~ "insider-lab is not installed"
    assert message =~ "mix escript.install hex insider_lab"
    assert message =~ "/home/me/.mix/escripts"
  end

  describe "no_nodes_message/4" do
    test "with nothing running, names mix mob.connect for Android and rules out iPhones" do
      message = Insider.no_nodes_message(:inspike, [], [], [])

      assert message =~ "No running node of inspike"
      assert message =~ "mix mob.connect --no-iex"
      assert message =~ "Physical iPhone: not supported"
      assert message =~ "pass it as --node NAME@127.0.0.1"
      refute message =~ "Registered names"
    end

    test "lists names that almost matched, for --node" do
      message = Insider.no_nodes_message(:inspike, [], [], ["inspike_ios_agent1@127.0.0.1"])

      assert message =~
               "Registered names that start with the app's (pass one as --node):\n" <>
                 "  inspike_ios_agent1@127.0.0.1"
    end

    test "with --device matching nothing, lists what is running" do
      message = Insider.no_nodes_message(:inspike, ["a@127.0.0.1"], ["zz99"], [])

      assert message =~ "--device zz99"
      assert message =~ "  a@127.0.0.1"
    end
  end

  test "ambiguous_message/1 lists the nodes and the selectors" do
    message = Insider.ambiguous_message(["a@127.0.0.1", "b@127.0.0.1"])

    assert message =~ "--node NODE or --device PATTERN"
    assert message =~ "  a@127.0.0.1\n  b@127.0.0.1"
  end
end
