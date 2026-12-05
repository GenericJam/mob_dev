defmodule MobDev.HotPushTest do
  use ExUnit.Case, async: true

  alias MobDev.HotPush

  # snapshot_beams/0 and push_changed/2 stat every BEAM in the build through
  # the single file server that every async test shares; on a loaded machine
  # that passed the 60 s default (MOB-339).
  @moduletag timeout: 300_000

  describe "select_runtime_beam_paths/4" do
    test "uses only active app beams when the build path has stale app output" do
      root = Path.join(System.tmp_dir!(), "mob_[edge]_paths_#{System.unique_integer()}")
      build_path = Path.join(root, "active-build")
      app_ebin = Path.join(root, "application-ebin")
      File.mkdir_p!(app_ebin)

      erlang_bootstrap = Path.join(app_ebin, "sample_app.beam")
      elixir_module = Path.join(app_ebin, "Elixir.SampleApp.beam")
      File.write!(erlang_bootstrap, "erlang")
      File.write!(elixir_module, "elixir")
      File.write!(Path.join(app_ebin, "sample_app.app"), "app metadata")

      stale_app_ebin = Path.join([build_path, "lib", "sample_app", "ebin"])
      File.mkdir_p!(stale_app_ebin)
      stale_bootstrap = Path.join(stale_app_ebin, "sample_app.beam")
      removed_module = Path.join(stale_app_ebin, "Elixir.RemovedModule.beam")
      File.write!(stale_bootstrap, "stale erlang")
      File.write!(removed_module, "removed")

      runtime_ebin = Path.join([build_path, "lib", "runtime_dep", "ebin"])
      File.mkdir_p!(runtime_ebin)
      runtime_module = Path.join(runtime_ebin, "Elixir.RuntimeDep.beam")
      File.write!(runtime_module, "runtime")

      dev_ebin = Path.join([build_path, "lib", "dev_tool", "ebin"])
      File.mkdir_p!(dev_ebin)
      File.write!(Path.join(dev_ebin, "Elixir.DevTool.beam"), "dev")

      on_exit(fn -> File.rm_rf!(root) end)

      runtime = MapSet.new(["sample_app", "runtime_dep"])

      selected =
        HotPush.select_runtime_beam_paths(build_path, app_ebin, runtime, "sample_app")

      assert selected == [
               runtime_module,
               elixir_module,
               erlang_bootstrap
             ]

      refute stale_bootstrap in selected
      refute removed_module in selected
    end
  end

  describe "select_runtime_beam_dirs/4" do
    test "selects the active application ebin and excludes stale build output" do
      root = Path.join(System.tmp_dir!(), "mob_[edge]_dirs_#{System.unique_integer()}")
      build_path = Path.join(root, "active-build")
      app_ebin = Path.join(root, "application-ebin")
      File.mkdir_p!(app_ebin)
      File.write!(Path.join(app_ebin, "sample_app.beam"), "erlang")
      File.write!(Path.join(app_ebin, "Elixir.SampleApp.beam"), "elixir")

      stale_app_ebin = Path.join([build_path, "lib", "sample_app", "ebin"])
      File.mkdir_p!(stale_app_ebin)
      File.write!(Path.join(stale_app_ebin, "sample_app.beam"), "stale erlang")
      File.write!(Path.join(stale_app_ebin, "Elixir.RemovedModule.beam"), "removed")

      dep_ebin = Path.join([build_path, "lib", "runtime_dep", "ebin"])
      File.mkdir_p!(dep_ebin)
      File.write!(Path.join(dep_ebin, "Elixir.RuntimeDep.beam"), "dep")

      dev_ebin = Path.join([build_path, "lib", "dev_tool", "ebin"])
      File.mkdir_p!(dev_ebin)
      File.write!(Path.join(dev_ebin, "Elixir.DevTool.beam"), "dev")

      on_exit(fn -> File.rm_rf!(root) end)

      dirs =
        HotPush.select_runtime_beam_dirs(
          build_path,
          app_ebin,
          MapSet.new(["sample_app", "runtime_dep"]),
          "sample_app"
        )

      assert dirs == [dep_ebin, app_ebin]
      refute dev_ebin in dirs
      refute stale_app_ebin in dirs

      staged_names =
        dirs
        |> Enum.flat_map(&File.ls!/1)
        |> MapSet.new()

      assert MapSet.subset?(
               MapSet.new([
                 "sample_app.beam",
                 "Elixir.SampleApp.beam",
                 "Elixir.RuntimeDep.beam"
               ]),
               staged_names
             )
    end
  end

  # ── snapshot_beams/0 ─────────────────────────────────────────────────────────

  describe "snapshot_beams/0" do
    test "returns a non-empty map" do
      assert map_size(HotPush.snapshot_beams()) > 0
    end

    test "all keys are .beam paths" do
      HotPush.snapshot_beams()
      |> Map.keys()
      |> Enum.each(fn path -> assert String.ends_with?(path, ".beam") end)
    end

    test "all values are integer mtimes" do
      HotPush.snapshot_beams()
      |> Map.values()
      |> Enum.each(fn mtime -> assert is_integer(mtime) end)
    end
  end

  # ── push_changed/2 ───────────────────────────────────────────────────────────

  describe "push_changed/2" do
    test "returns {0, [], []} when nothing changed since snapshot" do
      snapshot = HotPush.snapshot_beams()
      # Snapshot taken, no compile ran — nothing should differ.
      assert {0, [], []} = HotPush.push_changed([], snapshot)
    end

    test "detects beam files not in snapshot (empty snapshot)" do
      # Empty snapshot means every runtime beam is "new".
      # push_changed only counts runtime deps — not dev-only deps like mob_dev itself.
      {pushed, failed, _} = HotPush.push_changed([], %{})
      assert failed == []
      assert pushed > 0
    end

    test "does not push files that haven't changed" do
      snapshot = HotPush.snapshot_beams()
      # Immediately re-check — mtimes are identical, so nothing should be pushed.
      {pushed, _, _} = HotPush.push_changed([], snapshot)
      assert pushed == 0
    end

    test "returns ok with no nodes (no RPC attempted)" do
      snapshot = HotPush.snapshot_beams()
      # Even with an empty node list, must not raise.
      assert {_pushed, _failed, _not_reloaded} = HotPush.push_changed([], snapshot)
    end
  end

  # ── push_all/1 ───────────────────────────────────────────────────────────────

  describe "push_all/1" do
    test "returns {count, [], []} with no nodes" do
      {pushed, failed, not_reloaded} = HotPush.push_all([])
      assert is_integer(pushed)
      assert failed == []
      assert not_reloaded == []
    end

    test "push count is less than total beam files in _build" do
      # push_all only pushes runtime deps — dev-only deps (mob_dev itself, Bandit,
      # Phoenix, etc.) must be excluded even though their BEAMs are in the build path.
      total_beams =
        Mix.Project.build_path()
        |> Path.join("lib")
        |> File.ls!()
        |> Enum.map(&Path.join([Mix.Project.build_path(), "lib", &1, "ebin"]))
        |> Enum.filter(&File.dir?/1)
        |> Enum.flat_map(&File.ls!/1)
        |> Enum.count(&String.ends_with?(&1, ".beam"))

      {pushed, _, _} = HotPush.push_all([])
      assert pushed > 0
      assert pushed < total_beams
    end
  end

  describe "runtime_lib_names/0 (drives what actually gets pushed)" do
    # This is the function that decides the push set, and until now it had no
    # coverage: every other test hand-builds the MapSet it produces, so a
    # regression inside it stayed green. Driven here against mob_dev's own
    # project, which has both real runtime deps and only: :dev ones.
    test "keeps runtime deps and excludes dev-only ones" do
      libs = MobDev.HotPush.runtime_lib_names()

      assert MapSet.member?(libs, "mob_dev")

      for dev_only <- ["credo", "ex_slop", "mix_audit", "ex_doc"] do
        refute MapSet.member?(libs, dev_only),
               "#{dev_only} is only: :dev and must not be pushed to a device"
      end
    end

    test "traverses the project's own .app so extra_applications survive" do
      # The regression this guards: dropping project_app from the expansion
      # seed stops the project's .app being read at all, so a dependency
      # reachable only via `runtime: false` + `extra_applications:` — the
      # documented idiom for opting a build-time dep back into the runtime
      # application list — is silently never pushed. The app then boots and
      # dies with undef on first use.
      libs = MobDev.HotPush.runtime_lib_names()

      extra =
        Mix.Project.get().application()
        |> Keyword.get(:extra_applications, [])
        |> Enum.map(&to_string/1)

      for app <- extra do
        assert MapSet.member?(libs, app),
               "#{app} is in extra_applications and must survive the runtime filter"
      end
    end
  end

  describe "runtime_lib_names/1 with exclude_optional_apps" do
    # mint lists castore in optional_applications, but castore is not compiled
    # in this build.
    test "target: :android_release does not follow an unavailable optional app" do
      refute MapSet.member?(
               HotPush.runtime_lib_names(target: :android_release, exclude_optional_apps: []),
               "castore"
             )

      ExUnit.CaptureIO.capture_io(fn ->
        refute MapSet.member?(
                 HotPush.runtime_lib_names(
                   target: :android_release,
                   exclude_optional_apps: ["castore"]
                 ),
                 "castore"
               )
      end)
    end

    test "default (:dev) and iOS targets ignore exclusions and say so once" do
      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert MapSet.member?(
                   HotPush.runtime_lib_names(exclude_optional_apps: ["castore"]),
                   "castore"
                 )

          assert MapSet.member?(
                   HotPush.runtime_lib_names(target: :ios, exclude_optional_apps: ["castore"]),
                   "castore"
                 )

          assert MapSet.member?(
                   HotPush.runtime_lib_names(
                     target: :ios_release,
                     exclude_optional_apps: ["castore"]
                   ),
                   "castore"
                 )
        end)

      assert [line] = String.split(out, "\n", trim: true)
      assert line =~ "exclude_optional_apps only applies to Android release builds"
    end
  end

  describe "parse_exclude_optional_apps/1" do
    test "is [] without the key" do
      assert HotPush.parse_exclude_optional_apps([]) == []
    end

    test "takes atoms and strings" do
      assert HotPush.parse_exclude_optional_apps(exclude_optional_apps: [:igniter, "sourceror"]) ==
               ["igniter", "sourceror"]
    end

    test "raises on anything else" do
      for bad <- [:igniter, "igniter", [:igniter, 1], %{}] do
        assert_raise Mix.Error, ~r/exclude_optional_apps must be a list/, fn ->
          HotPush.parse_exclude_optional_apps(exclude_optional_apps: bad)
        end
      end
    end
  end

  describe "runtime_closure/3 (optional applications)" do
    @describetag :tmp_dir

    # phoenix's shape: jason and bandit are optional applications.
    setup %{tmp_dir: build} do
      write_app(build, "my_app", applications: ~w(kernel phoenix gettext_sigils)a)

      write_app(build, "phoenix",
        applications: ~w(kernel jason bandit)a,
        optional_applications: ~w(jason bandit)a
      )

      write_app(build, "gettext_sigils",
        applications: ~w(kernel igniter)a,
        optional_applications: ~w(igniter)a
      )

      write_app(build, "jason", applications: ~w(kernel)a)
      write_app(build, "igniter", applications: ~w(kernel sourceror)a)
      write_app(build, "sourceror", applications: ~w(kernel)a)
      :ok
    end

    test "follows optional applications, as mix release does", %{tmp_dir: build} do
      # An app that calls Jason without declaring it (ecto_sqlite3) relies on
      # this: jason ships because phoenix lists it.
      assert {libs, []} = HotPush.runtime_closure(MapSet.new(["my_app"]), build, [])

      for app <- ~w(my_app phoenix jason bandit gettext_sigils igniter sourceror) do
        assert MapSet.member?(libs, app), "#{app} should ship"
      end
    end

    test "leaves out an excluded optional app and what only it needs", %{tmp_dir: build} do
      assert {libs, excluded} =
               HotPush.runtime_closure(MapSet.new(["my_app"]), build, ["igniter"])

      refute MapSet.member?(libs, "igniter")
      refute MapSet.member?(libs, "sourceror")
      assert MapSet.member?(libs, "jason")
      assert excluded == [{"igniter", ["gettext_sigils"]}]
    end

    test "still ships an excluded app that something requires", %{tmp_dir: build} do
      write_app(build, "my_app", applications: ~w(kernel phoenix gettext_sigils jason)a)

      assert {libs, []} =
               HotPush.runtime_closure(MapSet.new(["my_app"]), build, ["jason"])

      assert MapSet.member?(libs, "jason")
    end

    test "ships an excluded app required in a later round", %{tmp_dir: build} do
      # phoenix lists jason as optional (round 1); a lib reached in round 2
      # requires it.
      write_app(build, "gettext_sigils", applications: ~w(kernel json_user)a)
      write_app(build, "json_user", applications: ~w(kernel jason)a)

      assert {libs, []} =
               HotPush.runtime_closure(MapSet.new(["my_app"]), build, ["jason"])

      assert MapSet.member?(libs, "jason")
    end

    test "reports each excluded app once per process", %{tmp_dir: build} do
      {libs, excluded} =
        HotPush.runtime_closure(MapSet.new(["my_app"]), build, ["igniter", "jason"])

      report = fn ->
        HotPush.report_exclusions(["igniter", "jason", "ignitor"], libs, excluded, build)
      end

      out = ExUnit.CaptureIO.capture_io(report)

      assert out =~
               "igniter left out of the runtime libs: optional for gettext_sigils, " <>
                 "listed in mob.exs exclude_optional_apps"

      assert out =~ "jason left out of the runtime libs: optional for phoenix"
      assert out =~ "ignitor is not an optional dependency of any shipped app (misspelled?)"
      assert ExUnit.CaptureIO.capture_io(report) == ""
    end

    test "says an excluded app that is required still ships", %{tmp_dir: build} do
      write_app(build, "my_app", applications: ~w(kernel phoenix jason)a)
      {libs, excluded} = HotPush.runtime_closure(MapSet.new(["my_app"]), build, ["jason"])

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          HotPush.report_exclusions(["jason"], libs, excluded, build)
        end)

      assert out =~ "jason is listed in mob.exs exclude_optional_apps but still ships"
    end

    defp write_app(build, name, props) do
      ebin = Path.join([build, "lib", name, "ebin"])
      File.mkdir_p!(ebin)
      term = {:application, String.to_atom(name), [{:vsn, ~c"1.0.0"} | props]}
      File.write!(Path.join(ebin, "#{name}.app"), :io_lib.format("~p.~n", [term]))
    end
  end

  describe "unclaimed_nodes/3 (MOB-330)" do
    test "a watcher's cached node is dropped once another session claims its device" do
      held = %MobDev.Device{
        platform: :android,
        type: :emulator,
        serial: "emulator-5560",
        node: :"app_android_5560@127.0.0.1"
      }

      free = %MobDev.Device{
        platform: :ios,
        type: :simulator,
        serial: "AAAAAAAA-1111-4111-8111-111111111111",
        node: :"app_ios_aaaaaaaa@127.0.0.1"
      }

      claim = %{id: "emulator-5560", platform: :android, kind: :emulator, workspace: nil}
      leases = %MobDev.DeviceLeases{claims: [Map.put(claim, :session, "Other")], session: "Me"}
      # A node discovery no longer sees is kept: nothing ties it to a claim.
      cached = [held.node, free.node, :"gone@127.0.0.1"]

      assert HotPush.unclaimed_nodes(cached, [held, free], leases) ==
               [free.node, :"gone@127.0.0.1"]

      # Claimed by this session: still ours to push to.
      assert HotPush.unclaimed_nodes(cached, [held, free], %{leases | session: "Other"}) ==
               cached
    end
  end
end

defmodule MobDev.HotPushNifTest do
  # Starts this VM's distribution and a real peer node standing in for the app.
  use ExUnit.Case, async: false

  alias MobDev.HotPush

  # A plugin NIF stub's shape: on_load tolerates a failed load_nif, so a
  # reload with the library already loaded would become current with every
  # NIF function raising nif_not_loaded (MOB-448). The peer has no library,
  # so here every load "fails" the same tolerated way; what the tests check is
  # which version the app ends up running.
  @nif_mod :mob448_fake_nif
  @plain_mod :mob448_plain

  setup_all do
    System.cmd("epmd", ["-daemon"], stderr_to_stdout: true)
    was_alive = Node.alive?()

    unless was_alive do
      {:ok, _} =
        Node.start(
          :"hot_push_nif_test_#{System.unique_integer([:positive])}@127.0.0.1",
          :longnames
        )
    end

    on_exit(fn -> unless was_alive, do: Node.stop() end)
  end

  setup do
    {:ok, peer, node} =
      :peer.start(%{
        name: :"hp_peer_#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    dir = Path.join(System.tmp_dir!(), "mob448_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      :peer.stop(peer)
      File.rm_rf!(dir)
    end)

    %{node: node, dir: dir}
  end

  defp nif_source(version) do
    """
    -module(#{@nif_mod}).
    -export([version/0, ping/0]).
    -on_load(init/0).
    init() ->
        case erlang:load_nif("/nonexistent/#{@nif_mod}", 0) of
            ok -> ok;
            {error, _} -> ok
        end.
    version() -> #{version}.
    ping() -> erlang:nif_error(nif_not_loaded).
    """
  end

  # A stub whose on_load returns load_nif's error: on a device whose native
  # build lacks the library, the first load fails.
  defp strict_nif_source do
    """
    -module(#{@nif_mod}).
    -export([ping/0]).
    -on_load(init/0).
    init() -> erlang:load_nif("/nonexistent/#{@nif_mod}", 0).
    ping() -> erlang:nif_error(nif_not_loaded).
    """
  end

  defp plain_source(version) do
    """
    -module(#{@plain_mod}).
    -export([version/0]).
    version() -> #{version}.
    """
  end

  defp compile!(source) do
    {:ok, tokens, _} = source |> String.to_charlist() |> :erl_scan.string()

    forms =
      tokens
      |> Enum.chunk_while(
        [],
        fn
          {:dot, _} = dot, acc -> {:cont, Enum.reverse([dot | acc]), []}
          tok, acc -> {:cont, [tok | acc]}
        end,
        fn [] -> {:cont, []} end
      )
      |> Enum.map(fn form_tokens ->
        {:ok, form} = :erl_parse.parse_form(form_tokens)
        form
      end)

    {:ok, _module, binary} = :compile.forms(forms, [:binary, :return_errors])
    binary
  end

  # Writes the BEAM where push_beams/2 reads it (the file name is the module).
  defp beam_file!(dir, module, binary) do
    path = Path.join(dir, "#{module}.beam")
    File.write!(path, binary)
    path
  end

  defp load_on_peer!(node, module, binary) do
    {:module, ^module} = :rpc.call(node, :code, :load_binary, [module, ~c"boot", binary])
  end

  test "loads_nif?/1 is true only for a BEAM that calls erlang:load_nif/2" do
    assert HotPush.loads_nif?(compile!(nif_source(1)))
    refute HotPush.loads_nif?(compile!(plain_source(1)))
    refute HotPush.loads_nif?("not a beam")
  end

  test "a changed NIF module is not reloaded and is reported; the app keeps the old one",
       %{node: node, dir: dir} do
    load_on_peer!(node, @nif_mod, compile!(nif_source(1)))
    path = beam_file!(dir, @nif_mod, compile!(nif_source(2)))

    assert HotPush.push_beams([node], [path]) == {0, [], [@nif_mod]}
    assert :rpc.call(node, @nif_mod, :version, []) == 1
    refute :rpc.call(node, :erlang, :check_old_code, [@nif_mod])
  end

  test "an unchanged NIF module is left alone without a report", %{node: node, dir: dir} do
    binary = compile!(nif_source(1))
    load_on_peer!(node, @nif_mod, binary)
    path = beam_file!(dir, @nif_mod, binary)

    assert HotPush.push_beams([node], [path]) == {0, [], []}
    # Not loaded again: a reload would have made the boot version old code.
    refute :rpc.call(node, :erlang, :check_old_code, [@nif_mod])
  end

  test "a NIF module the app hasn't loaded yet is loaded", %{node: node, dir: dir} do
    path = beam_file!(dir, @nif_mod, compile!(nif_source(2)))

    assert HotPush.push_beams([node], [path]) == {1, [], []}
    assert :rpc.call(node, @nif_mod, :version, []) == 2
  end

  test "a NIF module the app never had that won't load fails with the --native remedy",
       %{node: node, dir: dir} do
    path = beam_file!(dir, @nif_mod, compile!(strict_nif_source()))

    assert {0, [{@nif_mod, [{^node, reason}]}], []} = HotPush.push_beams([node], [path])
    assert reason == HotPush.nif_not_in_build()
    assert reason =~ "mix mob.deploy --native"
  end

  test "a module without a NIF still hot-loads", %{node: node, dir: dir} do
    load_on_peer!(node, @plain_mod, compile!(plain_source(1)))
    nif_path = beam_file!(dir, @nif_mod, compile!(nif_source(1)))
    load_on_peer!(node, @nif_mod, compile!(nif_source(1)))
    plain_path = beam_file!(dir, @plain_mod, compile!(plain_source(2)))

    assert HotPush.push_beams([node], [nif_path, plain_path]) == {1, [], []}
    assert :rpc.call(node, @plain_mod, :version, []) == 2
  end

  test "not_reloaded_warning/2 names the modules and the remedy" do
    line = HotPush.not_reloaded_warning([@nif_mod, MobAudioCapture.Nif], "Restart it.")

    assert line =~ ":mob448_fake_nif, MobAudioCapture.Nif"
    assert String.ends_with?(line, "Restart it.")
    assert HotPush.not_reloaded_warning([@nif_mod]) =~ "mix mob.connect"
  end
end
