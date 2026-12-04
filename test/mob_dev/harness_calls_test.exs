defmodule MobDev.HarnessCallsTest do
  # check!/2 runs in a fixture Mix project, which changes the cwd and
  # MIX_BUILD_PATH of the whole VM.
  use ExUnit.Case, async: false

  alias MobDev.HarnessCalls

  @moduletag :tmp_dir

  @harness MapSet.new([{:ui_tree, 0}, {:tap_xy, 2}, {:screenshot, 3}])

  # A compiled `mob_nif` with `attributes` (Erlang source lines), as the app's
  # _build holds it.
  defp mob_nif_beam(dir, attributes) do
    forms =
      for src <- ["-module(mob_nif)." | attributes] ++ ["-export([])."] do
        {:ok, tokens, _} = :erl_scan.string(String.to_charlist(src))
        {:ok, form} = :erl_parse.parse_form(tokens)
        form
      end

    {:ok, :mob_nif, binary} = :compile.forms(forms, [:binary])
    path = Path.join(dir, "mob_nif.beam")
    File.write!(path, binary)
    path
  end

  # Compiles `source` as `file` and writes each module's BEAM into `dir`.
  # The sources call `:mob_nif` functions mob_dev's mob doesn't have: keep the
  # compiler's warnings about them, and the log line from loading mob's stub
  # for its checks, out of the test output.
  defp app_beams(dir, file, source) do
    {{modules, _log}, _diagnostics} =
      Code.with_diagnostics(fn ->
        ExUnit.CaptureLog.with_log(fn -> Code.compile_string(source, file) end)
      end)

    for {module, binary} <- modules do
      path = Path.join(dir, "#{module}.beam")
      File.write!(path, binary)
      path
    end
  end

  describe "harness_nifs/1" do
    test "reads the -harness_nifs attribute", %{tmp_dir: dir} do
      beam = mob_nif_beam(dir, ["-harness_nifs([{tap_xy, 2}, {ui_tree, 0}])."])

      assert HarnessCalls.harness_nifs(beam) == {:ok, MapSet.new([{:tap_xy, 2}, {:ui_tree, 0}])}
    end

    test "a mob that predates the list is :unlisted, not an empty list", %{tmp_dir: dir} do
      # An empty list would pass every app, silently: the check would look like
      # it ran.
      assert HarnessCalls.harness_nifs(mob_nif_beam(dir, [])) == :unlisted
    end
  end

  describe "find_calls/2" do
    test "names the caller, file and line of each call and capture", %{tmp_dir: dir} do
      beams =
        app_beams(dir, "lib/demo/root.ex", """
        defmodule MobDev.HarnessCallsTest.Root do
          def mount(_params, _session, socket) do
            size = :mob_nif.tap_xy(1, 2)
            {:ok, {socket, size}}
          end

          def capture, do: &:mob_nif.screenshot/3

          # The literal is loaded before the line instruction of the call that
          # takes it, so the line before it is the IO.puts.
          def passed(y) do
            IO.puts(y)
            Task.async(&:mob_nif.ui_tree/0)
          end
        end
        """)

      assert [
               %{
                 module: MobDev.HarnessCallsTest.Root,
                 function: {:mount, 3},
                 file: "lib/demo/root.ex",
                 line: 3,
                 nif: {:tap_xy, 2}
               },
               %{function: {:capture, 0}, line: 7, nif: {:screenshot, 3}},
               %{function: {:passed, 1}, line: 13, nif: {:ui_tree, 0}}
             ] = HarnessCalls.find_calls(beams, @harness)
    end

    test "a call in an anonymous function names the function it is written in", %{
      tmp_dir: dir
    } do
      beams =
        app_beams(dir, "lib/demo/anon.ex", """
        defmodule MobDev.HarnessCallsTest.Anon do
          def taps(points), do: Enum.map(points, fn {x, y} -> :mob_nif.tap_xy(x, y) end)
        end
        """)

      assert [%{function: {:taps, 1}, line: 2, nif: {:tap_xy, 2}}] =
               HarnessCalls.find_calls(beams, @harness)
    end

    test "public NIFs and other modules' functions don't count", %{tmp_dir: dir} do
      beams =
        app_beams(dir, "lib/demo/clean.ex", """
        defmodule MobDev.HarnessCallsTest.Clean do
          def platform, do: :mob_nif.platform()
          def other, do: :other_mod.tap_xy(1, 2)
          # tap_xy/3 is not tap_xy/2.
          def arity, do: :mob_nif.tap_xy(1, 2, 3)
        end
        """)

      assert HarnessCalls.find_calls(beams, @harness) == []
    end
  end

  describe "line_table/1" do
    # OTP before 29 leaves `{:line, index}` in the disassembly, so the call's
    # file and line come from this; on OTP 29 the find_calls tests don't use it.
    test "maps line-instruction indexes to file and line", %{tmp_dir: dir} do
      [beam] =
        app_beams(dir, "lib/demo/table.ex", """
        defmodule MobDev.HarnessCallsTest.Table do
          def a do
            IO.puts(1)
            :mob_nif.tap_xy(1, 2)
          end
        #{String.duplicate("\n", 3000)}
          def far, do: :ok
        end
        """)

      table = beam |> HarnessCalls.line_table() |> Tuple.to_list()

      assert {"lib/demo/table.ex", 3} in table
      assert {"lib/demo/table.ex", 4} in table
      # Past 2047, a line takes the multi-byte compact form.
      assert {"lib/demo/table.ex", 3007} in table
    end
  end

  describe "shipped/2" do
    test "screenshot/3 only with the iOS opt-in" do
      assert HarnessCalls.shipped(:ios, ios_release_screenshot: true) ==
               MapSet.new([{:screenshot, 3}])

      assert HarnessCalls.shipped(:ios, []) == MapSet.new()
      assert HarnessCalls.shipped(:android, ios_release_screenshot: true) == MapSet.new()
    end
  end

  test "format_error/2 names each call and the public alternative" do
    message =
      HarnessCalls.format_error(
        [
          %{
            module: Demo.Root,
            function: {:mount, 3},
            file: "lib/demo/root.ex",
            line: 3,
            nif: {:screen_info, 0}
          },
          %{module: :demo_util, function: {:f, 0}, file: nil, line: nil, nif: {:tap_xy, 2}}
        ],
        :ios
      )

    assert message =~ "iOS release builds don't have"
    assert message =~ "Demo.Root.mount/3 (lib/demo/root.ex:3) calls :mob_nif.screen_info/0"
    assert message =~ ":demo_util.f/0 calls :mob_nif.tap_xy/2"
    assert message =~ "Mob.Device.screen_info/0"
  end

  describe "check!/2" do
    # The paths it scans are the part no pure test sees: a wrong compile path
    # finds no BEAMs and passes every app.
    setup %{tmp_dir: dir} do
      project = Path.join(dir, "app")
      File.mkdir_p!(project)

      File.write!(Path.join(project, "mix.exs"), """
      defmodule HarnessCallsFixture.MixProject do
        use Mix.Project
        def project, do: [app: :harness_fixture, version: "0.1.0"]
      end
      """)

      previous = System.get_env("MIX_BUILD_PATH")

      on_exit(fn ->
        if previous,
          do: System.put_env("MIX_BUILD_PATH", previous),
          else: System.delete_env("MIX_BUILD_PATH")
      end)

      %{project: project}
    end

    defp in_fixture(project, harness_attribute, app_source, fun) do
      Mix.ProjectStack.on_clean_slate(fn ->
        Mix.Project.in_project(:harness_fixture, project, fn _ ->
          build = Path.join(project, "_build/prod")
          System.put_env("MIX_BUILD_PATH", build)
          mob_ebin = Path.join(build, "lib/mob/ebin")
          app_ebin = Path.join(build, "lib/harness_fixture/ebin")
          File.mkdir_p!(mob_ebin)
          File.mkdir_p!(app_ebin)
          mob_nif_beam(mob_ebin, harness_attribute)
          app_beams(app_ebin, "lib/harness_fixture/root.ex", app_source)
          fun.()
        end)
      end)
    end

    @calls_screenshot """
    defmodule MobDev.HarnessCallsTest.Shot do
      def shot, do: :mob_nif.screenshot(1, 2, 3)
    end
    """

    test "raises naming the app's call", %{project: project} do
      in_fixture(project, ["-harness_nifs([{screenshot, 3}])."], @calls_screenshot, fn ->
        error = assert_raise Mix.Error, fn -> HarnessCalls.check!(:android, []) end

        assert error.message =~
                 "MobDev.HarnessCallsTest.Shot.shot/0 (lib/harness_fixture/root.ex:2) " <>
                   "calls :mob_nif.screenshot/3"
      end)
    end

    test "passes a call the iOS release ships by opt-in", %{project: project} do
      in_fixture(project, ["-harness_nifs([{screenshot, 3}])."], @calls_screenshot, fn ->
        assert HarnessCalls.check!(:ios, ios_release_screenshot: true) == :ok
        assert_raise Mix.Error, fn -> HarnessCalls.check!(:ios, []) end
      end)
    end

    test "says it can't check when the app's mob predates the list", %{project: project} do
      in_fixture(project, [], @calls_screenshot, fn ->
        out = ExUnit.CaptureIO.capture_io(fn -> HarnessCalls.check!(:ios, []) end)
        assert out =~ "can't check the app"
      end)
    end
  end
end
