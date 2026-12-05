defmodule Mix.Tasks.Mob.Push do
  use Mix.Task

  @shortdoc "Compile and hot-push changed modules to running mob devices"

  @moduledoc """
  Compiles the project and hot-pushes updated BEAM modules to all running
  Android and iOS devices — no app restart.

  The apps must already be running (start them with `mix mob.connect` or
  `mix mob.deploy` first). Modules are loaded into the live BEAM in place,
  equivalent to calling `nl(Module)` in IEx for each changed module. A device
  another `agent-device` session has claimed is skipped (see
  `MobDev.DeviceLeases`).

  Only BEAMs are pushed, never native code: if a plugin with a NIF was
  activated since the last `mix mob.deploy --native`, it warns that the
  installed app was built without it (see `MobDev.Plugin.NifActivation`).

  A changed NIF module (one that calls `erlang:load_nif/2`) is not loaded:
  reloading it would leave its NIF functions raising `:nif_not_loaded`. The
  push names it; `mix mob.deploy` and an app restart run it (see
  `MobDev.HotPush`).

  Options:
    --all      Push all modules, not just those changed since last compile
    --cookie   Use this cookie instead of the app's private one. `mob_secret`
               (apps built against a mob from before MOB-49) is tried after
               the private cookie instead; any other value is used alone

  Examples:
      mix mob.push
      mix mob.push --all
      mix mob.push --cookie my_cookie

  ## Under the hood

  `mix mob.push` is a scripted version of the IEx hot-code-push workflow:

      mix compile

      # For each changed module, on each connected node:
      nl(MyApp.SomeScreen)
      # which calls:
      :rpc.call(node, :code, :load_binary, [MyApp.SomeScreen, path, beam_binary])

  The `nl/1` built-in in IEx does the same thing for a single module. `mix mob.push`
  does it for all changed modules across all connected nodes in one shot.
  """

  @impl Mix.Task
  def run(args) do
    {opts, _, _} =
      OptionParser.parse(args,
        switches: [all: :boolean, cookie: :string],
        aliases: [c: :cookie]
      )

    push_all = Keyword.get(opts, :all, false)
    cookie = Keyword.get(opts, :cookie)

    IO.puts("")

    snapshot = MobDev.HotPush.snapshot_beams()
    Mix.Task.run("compile")

    IO.puts("\n#{IO.ANSI.cyan()}Connecting to devices...#{IO.ANSI.reset()}")
    nodes = MobDev.HotPush.connect(cookie: cookie)

    if nodes == [] do
      IO.puts("#{IO.ANSI.yellow()}No running nodes found.#{IO.ANSI.reset()}")
      IO.puts("Start apps first: mix mob.connect")
      if hint = MobDev.DistCookie.connect_failure_hint(cookie), do: IO.puts(hint)
    else
      IO.puts("  Connected: #{Enum.map_join(nodes, ", ", &to_string/1)}")

      # Hot-push can't add a NIF to the installed binary (MOB-281).
      nodes
      |> MobDev.Plugin.NifActivation.node_platforms(Mix.Project.config()[:app])
      |> MobDev.Plugin.NifActivation.warn_stale_build()

      IO.puts("#{IO.ANSI.cyan()}Pushing modules...#{IO.ANSI.reset()}")

      {pushed, failed, not_reloaded} =
        if push_all,
          do: MobDev.HotPush.push_all(nodes),
          else: MobDev.HotPush.push_changed(nodes, snapshot)

      if pushed == 0 and failed == [] and not_reloaded == [] do
        IO.puts("  #{IO.ANSI.yellow()}Nothing changed.#{IO.ANSI.reset()}")
      else
        if pushed > 0 do
          IO.puts("  #{IO.ANSI.green()}✓ #{pushed} module(s) pushed#{IO.ANSI.reset()}")
        end

        Enum.each(failed, fn {mod, reason} ->
          IO.puts("  #{IO.ANSI.red()}✗ #{mod}: #{inspect(reason)}#{IO.ANSI.reset()}")
        end)

        if not_reloaded != [] do
          IO.puts(
            "  #{IO.ANSI.yellow()}#{MobDev.HotPush.not_reloaded_warning(not_reloaded)}" <>
              IO.ANSI.reset()
          )
        end
      end
    end
  end
end
