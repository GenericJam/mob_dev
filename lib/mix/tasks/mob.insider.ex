defmodule Mix.Tasks.Mob.Insider do
  use Mix.Task

  @shortdoc "Observe a running dev app with Insider (insider-lab live)"

  @moduledoc """
  Points [Insider](https://hexdocs.pm/insider) at the app running on a
  simulator, emulator or Android phone, so a coding agent can watch it while
  troubleshooting: Logger events (warnings and errors by default), crash and
  supervisor reports, telemetry, VM and process samples (mailbox lengths and
  message shapes, never their values). **Dev builds deployed with
  `mix mob.deploy` only.** New in mob_dev 0.7.37.

      mix mob.insider                          # print the target and the core commands
      mix mob.insider capabilities --load      # run `insider-lab live capabilities` on the app
      mix mob.insider digest --session live-3 --since-mark --human

  Without arguments it prints, for each running node of this project, the
  `N=(--node ... --cookie-file ...)` line to use with `insider-lab live`
  directly, then the core commands (`capabilities --load`, `welcome`, `start`,
  `mark`, `digest --since-mark`, `events`, `stop`).

  With arguments, `mix mob.insider OPERATION [ARGS...]` runs
  `insider-lab live OPERATION --node NODE --cookie-file PATH ARGS...` on the
  app's node and exits with insider-lab's status. Repeated calls are quicker
  with the printed `N` line and `insider-lab` itself. `help` and `report` take
  no target: they run as `insider-lab live OPERATION ARGS...` without looking
  for a node; so does `reports`, unless `--node` or `--device` names one.

  Nodes are recognised by the names mob_dev gives them (`<app>_ios`,
  `<app>_ios_<simulator UDID prefix>`, `<app>_android[_<serial>]`). One deployed
  with a custom suffix (`mix mob.deploy --node-suffix`) needs
  `--node NAME@127.0.0.1`; when no node is found, the names that start with
  the app's are listed.

  ## Options

    * `--node NODE` — the node to observe; skips discovery.
    * `--device PATTERN` (`-d`) — choose among several running nodes by part of
      the name: a simulator's UDID prefix, an Android serial (`emulator-5554`).
      Repeatable.

  These two go anywhere. Every other argument goes to `insider-lab` after the
  operation, so the operation comes first: `mix mob.insider --timeout-ms 10000
  capabilities` is refused, `mix mob.insider capabilities --timeout-ms 10000`
  works. After `--` all arguments go to `insider-lab`.
  `mix mob.insider help OPERATION` lists an operation's flags.

  ## Requirements

    * The CLI: `mix escript.install hex insider_lab`, with Mix's escripts
      directory (usually `~/.mix/escripts`) on PATH. The task also finds it
      there when it isn't on PATH.
    * Nothing in the app: no `:insider` dependency (`capabilities --load`
      pushes Insider into the node) and no config. Insider trusts only the
      node's own environment, and Mix doesn't run on a device, so mob_dev
      (0.7.37 or later) sets it in the config it bakes into the build
      (`MobDev.AppConfig`): development for builds deployed with
      `mix mob.deploy`, production for `mix mob.release` builds, which
      Insider refuses to observe.
    * The node registered in this Mac's EPMD: an iOS simulator does so on its
      own; an Android emulator or phone only through the tunnels
      `mix mob.connect --no-iex` sets up. A physical iPhone is not supported:
      its node is named after the phone's IP, and insider-lab observes only
      nodes on this machine.

  The cookie is the project's private distribution cookie
  (`MobDev.DistCookie`), passed as a file (`~/.mob/dist_cookies/...`, mode
  0600), never on the command line.

  In a dev node Insider discloses values richly (the `rich` profile), on the
  assumption that a dev app holds no real personal data. When it does, add the
  dependency `{:insider, "~> 0.1.5", only: :dev}` and, in `config/config.exs`,
  `if config_env() == :dev, do: config(:insider, :live_disclosure, :strict)`.
  Both stay dev-only: Mix warns about configuration for an application that
  isn't a dependency in the current environment. `mix mob.release` builds run
  in the dev Mix env too, so the dependency ships in them; their forced
  `:production` environment keeps Insider refusing there.
  """

  alias MobDev.{DistCookie, Insider, Tunnel}

  @impl Mix.Task
  def run(args) do
    case Insider.parse_args(args) do
      {:ok, request} ->
        run(request, Mix.Project.config()[:app], MobDev.Config.bundle_id())

      {:error, message} ->
        Mix.raise(message)
    end
  end

  @doc false
  # The task with the project injected, so it can be driven against an app
  # other than the current Mix project.
  @spec run(Insider.request(), atom(), String.t()) :: :ok
  def run(request, app, bundle_id) do
    if Insider.targets_node?(request),
      do: run_on_node(request, app, bundle_id),
      else: run_escript!(Insider.command(request.operation, nil, nil, request.rest))
  end

  defp run_on_node(request, app, bundle_id) do
    cookie_file = DistCookie.default_path(bundle_id)
    DistCookie.load_or_create!(cookie_file)
    epmd_names = if request.node, do: [], else: Tunnel.epmd_names()
    nodes = if request.node, do: [request.node], else: Insider.app_nodes(epmd_names, app)

    case {request.operation, Insider.select_node(request, nodes)} do
      {_operation, {:error, :none}} ->
        near = Insider.near_misses(epmd_names, app)
        Mix.raise(Insider.no_nodes_message(app, nodes, request.devices, near))

      {nil, {:error, {:ambiguous, several}}} ->
        Mix.shell().info(Insider.overview(several, cookie_file, escript(), escripts_dir()))

      {nil, {:ok, node}} ->
        Mix.shell().info(Insider.overview([node], cookie_file, escript(), escripts_dir()))

      {_operation, {:error, {:ambiguous, several}}} ->
        Mix.raise(Insider.ambiguous_message(several))

      {operation, {:ok, node}} ->
        run_escript!(Insider.command(operation, node, cookie_file, request.rest))
    end
  end

  defp run_escript!(command) do
    path =
      case escript() do
        {_where, path} -> path
        :missing -> Mix.raise(Insider.missing_escript_message(escripts_dir()))
      end

    {_out, status} = System.cmd(path, command, into: IO.binstream())
    if status != 0, do: exit({:shutdown, status})
    :ok
  end

  defp escript, do: Insider.locate_escript(escripts_dir())
  defp escripts_dir, do: Mix.path_for(:escripts)
end
