defmodule MobDev.InsiderTest do
  use ExUnit.Case, async: true

  alias MobDev.Insider

  @cookie_file "/Users/me/.mob/dist_cookies/ab10"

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

    test "an option first is not an operation" do
      assert {:ok, %{operation: nil, rest: ["--load"]}} = Insider.parse_args(["--load"])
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

  test "command/4 puts the target right after the operation" do
    assert Insider.command("start", "n@127.0.0.1", @cookie_file, ~w(--component logger)) ==
             ~w(live start --node n@127.0.0.1 --cookie-file #{@cookie_file} --component logger)
  end

  describe "overview/4" do
    test "gives the N line and the core commands for one node" do
      text = Insider.overview(["inspike_ios_d134e7bc@127.0.0.1"], @cookie_file, "/bin/il", "/x")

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
    end

    test "lists an N line per node when several run" do
      text = Insider.overview(["a@127.0.0.1", "b@127.0.0.1"], @cookie_file, "/bin/il", "/x")

      assert text =~ "N=(--node 'a@127.0.0.1'"
      assert text =~ "N=(--node 'b@127.0.0.1'"
      assert text =~ "Set N to the line"
    end

    test "adds the install steps when insider-lab is not on PATH" do
      text = Insider.overview(["a@127.0.0.1"], @cookie_file, nil, "/home/me/.mix/escripts")

      assert text =~ "mix escript.install hex insider_lab"
      assert text =~ ~s(export PATH="/home/me/.mix/escripts:$PATH")
    end

    test "quotes a path with a space or a quote as one shell word" do
      text = Insider.overview(["a@127.0.0.1"], "/Users/Jo O'Neil/c", "/bin/il", "/x")
      assert text =~ ~S(--cookie-file '/Users/Jo O'\''Neil/c')
    end
  end

  test "missing_escript_message/1 says how to install and where PATH must point" do
    message = Insider.missing_escript_message("/home/me/.mix/escripts")

    assert message =~ "insider-lab is not on PATH"
    assert message =~ "mix escript.install hex insider_lab"
    assert message =~ "/home/me/.mix/escripts"
  end

  describe "no_nodes_message/3" do
    test "with nothing running, names mix mob.connect for Android and rules out iPhones" do
      message = Insider.no_nodes_message(:inspike, [], [])

      assert message =~ "No running node of inspike"
      assert message =~ "mix mob.connect --no-iex"
      assert message =~ "Physical iPhone: not supported"
    end

    test "with --device matching nothing, lists what is running" do
      message = Insider.no_nodes_message(:inspike, ["a@127.0.0.1"], ["zz99"])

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
