defmodule MobDev.HotPush do
  @moduledoc """
  Connects to already-running device nodes and hot-pushes BEAM modules via RPC.

  Unlike `MobDev.Deployer`, this does NOT restart apps — modules are loaded
  into the running BEAM in place, just like `nl/1` in IEx.

  NIF modules are the exception (MOB-448). A module that calls
  `erlang:load_nif/2` is loaded only when the app doesn't have it loaded yet.
  If the app runs the same code it's skipped. If the code changed, it's
  skipped and reported in the `not_reloaded` list, because the app has to
  restart to run it. Reloading such a module runs its `on_load` again, and
  `load_nif` fails for a library that's already loaded and has no `upgrade`
  callback (every statically linked plugin NIF). A stub whose `on_load`
  tolerates that failure becomes current anyway, so every NIF function raises
  `:nif_not_loaded` until the app restarts.

  Requires apps to already be running (start with `mix mob.connect` or
  `mix mob.deploy` first).
  """

  @typedoc """
  `{pushed, failed, not_reloaded}`: how many modules were loaded, the
  `{module, reason}` pairs that failed, and the changed modules that weren't
  loaded because the app has to restart to run them (see the moduledoc).
  """
  @type push_result :: {non_neg_integer(), [{module(), term()}], [module()]}

  @hot_load_only_remedy "Run `mix mob.deploy` to write them to the device, then " <>
                          "restart the app (`mix mob.connect` restarts it); on a " <>
                          "physical iPhone run `mix mob.deploy --native`."

  @doc """
  The failure reason for a NIF module the app never had and that won't load:
  its native library is not in the installed build (typically a plugin
  activated since the last native build), so only a native deploy helps.
  """
  @spec nif_not_in_build() :: String.t()
  def nif_not_in_build,
    do:
      "its NIF is not in the app's native build (a plugin activated since the " <>
        "last `mix mob.deploy --native`?); run `mix mob.deploy --native`"

  alias MobDev.{Device, DeviceLeases, DistCookie, Tunnel}
  alias MobDev.Discovery.{Android, IOS}

  @doc """
  Sets up adb tunnels (idempotent) and connects to all running device nodes.
  Returns list of connected node atoms.

  Devices another agent-device session has claimed are skipped
  (`MobDev.DeviceLeases`): this pushes to every device, so none is named.
  """
  @spec connect(keyword()) :: [node()]
  def connect(opts \\ []) do
    {nodes, _devices, _leases} = connect_unclaimed(opts)
    nodes
  end

  @doc """
  `connect/1` again for a long-running watcher, plus the `cached` nodes it
  connected to before that still answer, so a node discovery misses once is
  not dropped. A cached node on a device another session has claimed since
  is dropped, so the next push leaves it alone.
  """
  @spec reconnect([node()], keyword()) :: [node()]
  def reconnect(cached, opts \\ []) do
    {nodes, devices, leases} = connect_unclaimed(opts)

    alive =
      cached
      |> unclaimed_nodes(devices, leases)
      |> Enum.filter(&(Node.connect(&1) == true))

    Enum.uniq(alive ++ nodes)
  end

  @doc false
  # The `nodes` not running on a device in `devices` that another session
  # has claimed. A node is tied to its device by the node name discovery
  # gave the device, the name connect/1 dials it by.
  @spec unclaimed_nodes([node()], [Device.t()], DeviceLeases.t()) :: [node()]
  def unclaimed_nodes(nodes, devices, leases) do
    {_free, claimed} = DeviceLeases.partition(devices, leases)
    claimed_nodes = MapSet.new(claimed, fn {device, _claim} -> device.node end)
    Enum.reject(nodes, &MapSet.member?(claimed_nodes, &1))
  end

  defp connect_unclaimed(opts) do
    cookies = opts |> Keyword.get(:cookie) |> DistCookie.candidates()
    leases = Keyword.get_lazy(opts, :leases, &DeviceLeases.load/0)
    devices = Android.list_devices() ++ IOS.list_simulators()

    nodes =
      devices
      |> DeviceLeases.exclude_claimed(leases, "Not pushing to it.")
      |> Enum.flat_map(fn device ->
        case Tunnel.setup(device) do
          {:ok, d} -> [d]
          _ -> []
        end
      end)
      |> Enum.flat_map(fn device ->
        ensure_local_dist(hd(cookies))

        case DistCookie.connect(device.node, cookies) do
          {:ok, _cookie} -> [device.node]
          :error -> []
        end
      end)

    {nodes, devices, leases}
  end

  @doc """
  Pushes all compiled BEAM files from the active Mix build path to `nodes`.

  Only pushes BEAMs for runtime dependencies — deps marked `only: :dev` or
  `runtime: false` in `mix.exs` (and their transitive deps) are excluded.
  This prevents dev tooling (mob_dev, Bandit, Phoenix, etc.) from being pushed
  to the device when using `path:` deps during local framework development.

  Returns `t:push_result/0`.
  """
  @spec push_all([node()]) :: push_result()
  def push_all(nodes) do
    beams = runtime_beam_paths()
    push_beams(nodes, beams)
  end

  @doc """
  Takes a snapshot of current BEAM mtimes for runtime deps only.
  Pass the result to `push_changed/2` before and after compiling to get only
  the modules that actually changed.
  """
  @spec snapshot_beams() :: %{String.t() => non_neg_integer()}
  def snapshot_beams do
    runtime_beam_paths()
    |> Map.new(fn path ->
      mtime =
        case File.stat(path, time: :posix) do
          {:ok, %{mtime: t}} -> t
          _ -> 0
        end

      {path, mtime}
    end)
  end

  @doc """
  Pushes BEAM files that changed since `snapshot` (from `snapshot_beams/0`).
  Returns `t:push_result/0`; the pushed count is 0 if nothing changed.
  """
  @spec push_changed([node()], %{String.t() => non_neg_integer()}) :: push_result()
  def push_changed(nodes, snapshot) do
    beams =
      runtime_beam_paths()
      |> Enum.filter(fn path ->
        current_mtime =
          case File.stat(path, time: :posix) do
            {:ok, %{mtime: t}} -> t
            _ -> 0
          end

        current_mtime != Map.get(snapshot, path, 0)
      end)

    push_beams(nodes, beams)
  end

  # ── Runtime dep filtering ────────────────────────────────────────────────────

  # Returns only BEAM paths that belong to the app's runtime dependency tree.
  # Excludes deps marked only: :dev or runtime: false in mix.exs, and all of
  # their transitive deps (resolved via OTP .app files).
  defp runtime_beam_paths do
    runtime = runtime_lib_names()
    project_app = to_string(Mix.Project.config()[:app])

    select_runtime_beam_paths(
      Mix.Project.build_path(),
      app_compile_path(),
      runtime,
      project_app
    )
  end

  @doc """
  Returns ebin directories for runtime deps only (no dev-only tooling).
  Used by `Deployer` so the filesystem push matches the dist push scope, and by
  `ReleaseAndroid` with `target: :android_release`.
  """
  @spec runtime_beam_dirs(keyword()) :: [String.t()]
  def runtime_beam_dirs(opts \\ []) do
    runtime = runtime_lib_names(opts)
    project_app = to_string(Mix.Project.config()[:app])

    select_runtime_beam_dirs(
      Mix.Project.build_path(),
      app_compile_path(),
      runtime,
      project_app
    )
  end

  @doc false
  @spec select_runtime_beam_paths(String.t(), String.t(), MapSet.t(String.t()), String.t()) ::
          [String.t()]
  def select_runtime_beam_paths(build_path, compile_path, runtime, project_app) do
    build_path
    |> select_runtime_beam_dirs(compile_path, runtime, project_app)
    |> Enum.flat_map(&beam_files/1)
  end

  @doc false
  @spec select_runtime_beam_dirs(String.t(), String.t(), MapSet.t(String.t()), String.t()) ::
          [String.t()]
  def select_runtime_beam_dirs(build_path, compile_path, runtime, project_app) do
    lib_path = Path.join(build_path, "lib")

    runtime_dirs =
      case File.ls(lib_path) do
        {:ok, libs} ->
          libs
          |> Enum.filter(&(MapSet.member?(runtime, &1) and &1 != project_app))
          |> Enum.map(&Path.join([lib_path, &1, "ebin"]))
          |> Enum.filter(&File.dir?/1)

        {:error, _} ->
          []
      end

    dependency_dirs = Enum.sort(runtime_dirs)

    if File.dir?(compile_path), do: dependency_dirs ++ [compile_path], else: dependency_dirs
  end

  # Mix.Project.compile_path/0 RAISES for an umbrella root ("umbrellas have no
  # app"), where the previous hardcoded _build/dev wildcard just returned
  # nothing. mob does not support umbrellas (MobDev.AdoptGuard refuses them
  # outright), so fail with that message rather than leaking Mix's internal
  # error out of a deploy.
  #
  # Every BEAM set that ships the app's own ebin (the filesystem and dist pushes
  # of `mix mob.deploy`, `mix mob.watch`/`mob.push`, the Android release) comes
  # through here, so this is where the generated `mob_app_config` module is
  # (re)written next to <app>.beam: one hook instead of one per platform.
  defp app_compile_path do
    if Mix.Project.umbrella?() do
      Mix.raise(
        "mob does not support umbrella applications — run mix mob.deploy from a " <>
          "child app, not the umbrella root"
      )
    end

    compile_path = Mix.Project.compile_path()
    MobDev.AppConfig.write!(compile_path)
    compile_path
  end

  @doc """
  Names of the libs that ship to the device: the project's runtime deps and
  their transitive applications, minus deps marked `only: :dev` or
  `runtime: false` (unless re-declared in `extra_applications`). Decides what
  gets pushed, and which deps `MobDev.Plugin.NifActivation` treats as device
  plugins.

  A dep's `optional_applications` are followed like its other applications,
  as `mix release` does: an optional app ships when it is compiled. On Android
  release builds (`target: :android_release`), the apps named in `mob.exs`'s
  `exclude_optional_apps` are not followed through an optional edge; each one
  that is compiled and left out that way is logged. One that something requires
  (not optionally) still ships. Development deploys/pushes and all iOS paths
  ignore `exclude_optional_apps` and log once when it is set.

  Options:

    * `:target` - `:android_release` applies `exclude_optional_apps`. Every
      other target (default `:dev`, `:ios`, `:ios_release`) ignores it and
      retains all compiled optional applications.
    * `:exclude_optional_apps` - explicit list to use instead of reading
      `mob.exs` (only applied when `target: :android_release`).
    * `:notify_ignored` - when `false`, suppresses the one-time notice on
      non-`:android_release` targets (used by non-build inspections such as
      `mix mob.doctor`). Defaults to `true`.
    * `:report_exclusions` - when `false`, the `exclude_optional_apps`
      outcome of an `:android_release` closure is not printed (used by
      `mix mob.security_scan`, whose `--json` output must stay JSON).
      Defaults to `true`.
  """
  @spec runtime_lib_names(keyword()) :: MapSet.t(String.t())
  def runtime_lib_names(opts \\ []) do
    config = Mix.Project.config()
    project_app = to_string(config[:app])

    # Direct runtime deps: no only: :dev and not runtime: false
    direct =
      config
      |> Keyword.get(:deps, [])
      |> Enum.flat_map(&dep_runtime_name/1)
      |> MapSet.new()

    # Seed with the project itself so its OWN .app is traversed. A dependency
    # can be reachable only through the project's `applications:` list — the
    # documented `runtime: false` + `extra_applications:` idiom, where
    # extra_applications deliberately overrides the runtime: false flag. Drop
    # the seed and those libs are never pushed; the app boots and dies with
    # undef on first use, which is the same failure class this module exists
    # to avoid.
    #
    # The reason the seed was previously removed is real though: the project's
    # .app also lists `only: :dev` deps under MIX_ENV=dev, which leaked them
    # into the runtime set and contradicted this module's docs. So expand
    # first, then subtract the deps we know are dev-only or runtime: false.
    # project_app itself is excluded at the directory-selection step
    # (select_runtime_beam_dirs/4), where the stale-output concern lives.
    build_path = Mix.Project.build_path()
    exclude = exclusions(opts)

    optional_availability =
      if Keyword.get(opts, :target, :dev) == :android_release,
        do: {:compiled_or_bundled, MobDev.OtpAudit.bundled_runtime_libs()},
        else: :all

    {expanded, excluded} =
      direct
      |> MapSet.put(project_app)
      |> runtime_closure(build_path, exclude, optional_availability)

    if Keyword.get(opts, :report_exclusions, true),
      do: report_exclusions(exclude, expanded, excluded, build_path)

    MapSet.difference(expanded, non_runtime_dep_names(config))
  end

  defp exclusions(opts) do
    case Keyword.get(opts, :target, :dev) do
      :android_release ->
        if Keyword.has_key?(opts, :exclude_optional_apps) do
          parse_exclude_optional_apps(Keyword.take(opts, [:exclude_optional_apps]))
        else
          exclude_optional_apps()
        end

      _other ->
        maybe_notify_ignored_exclusions(opts)
        []
    end
  end

  defp maybe_notify_ignored_exclusions(opts) do
    raw =
      if Keyword.has_key?(opts, :exclude_optional_apps),
        do: opts[:exclude_optional_apps],
        else: MobDev.Config.load_mob_config()[:exclude_optional_apps]

    if raw not in [nil, []] and Keyword.get(opts, :notify_ignored, true) do
      say_once(
        :ignored_exclusions,
        "  exclude_optional_apps only applies to Android release builds " <>
          "(mix mob.release --android); ignored here"
      )
    end

    :ok
  end

  @doc false
  # `mob.exs`'s `exclude_optional_apps` (including any `import_config` such as
  # `mob.local.exs`), validated as strings. Uncached so edits to `mob.exs` or
  # imported files take effect immediately in long-lived processes.
  @spec exclude_optional_apps() :: [String.t()]
  def exclude_optional_apps do
    parse_exclude_optional_apps(MobDev.Config.load_mob_config())
  end

  @doc false
  # `exclude_optional_apps` out of a loaded mob.exs `:mob_dev` config, as
  # strings. Public for testing.
  @spec parse_exclude_optional_apps(keyword()) :: [String.t()]
  def parse_exclude_optional_apps(mob_config) do
    case mob_config[:exclude_optional_apps] do
      nil ->
        []

      apps when is_list(apps) ->
        if Enum.all?(apps, &(is_atom(&1) or is_binary(&1))),
          do: Enum.map(apps, &to_string/1),
          else: bad_excluded_optional_apps!(apps)

      other ->
        bad_excluded_optional_apps!(other)
    end
  end

  defp bad_excluded_optional_apps!(value) do
    Mix.raise(
      "mob.exs: exclude_optional_apps must be a list of application names, got: " <>
        inspect(value)
    )
  end

  @doc false
  # Says, once per process, what each name of `exclude` did: left out (when
  # it is compiled), still shipped because something requires it, or never
  # met on an optional edge (a misspelled name, or not a dependency).
  # `expanded` and `excluded` are runtime_closure/3's result. Public for
  # testing.
  @spec report_exclusions(
          [String.t()],
          MapSet.t(String.t()),
          [{String.t(), [String.t()]}],
          Path.t()
        ) ::
          :ok
  def report_exclusions(exclude, expanded, excluded, build_path) do
    left_out = Map.new(excluded)

    for app <- exclude do
      cond do
        parents = left_out[app] ->
          if File.dir?(Path.join([build_path, "lib", app, "ebin"])) or
               MapSet.member?(MobDev.OtpAudit.bundled_runtime_libs(), app) do
            say_once(
              {:excluded, app},
              "  #{app} left out of the runtime libs: optional for " <>
                "#{Enum.join(parents, ", ")}, listed in mob.exs exclude_optional_apps"
            )
          end

        MapSet.member?(expanded, app) ->
          say_once(
            {:excluded, app},
            "  #{app} is listed in mob.exs exclude_optional_apps but still ships: " <>
              "the project or another shipped app requires it"
          )

        true ->
          say_once(
            {:excluded, app},
            [
              :yellow,
              "  mob.exs exclude_optional_apps: #{app} is not an optional dependency " <>
                "of any shipped app (misspelled?)",
              :reset
            ]
          )
      end
    end

    :ok
  end

  defp say_once(what, message) do
    key = {__MODULE__, :said, File.cwd!(), what}

    unless Process.get(key) do
      Process.put(key, true)
      Mix.shell().info(message)
    end

    :ok
  end

  @doc false
  # `seeds` and every lib they need, transitively, through the `.app` files
  # under `build_path`, plus the apps of `exclude` left out because they were
  # reached only through optional edges: `[{app, [parent, ...]}]`, sorted.
  # Public for testing.
  @spec runtime_closure(MapSet.t(String.t()), Path.t(), [String.t()]) ::
          {MapSet.t(String.t()), [{String.t(), [String.t()]}]}
  def runtime_closure(seeds, build_path, exclude) do
    runtime_closure(seeds, build_path, exclude, :all)
  end

  defp runtime_closure(seeds, build_path, exclude, optional_availability) do
    {libs, skipped} =
      expand_runtime_libs(
        seeds,
        seeds,
        build_path,
        exclude,
        optional_availability,
        %{}
      )

    excluded =
      skipped
      |> Enum.reject(fn {app, _} -> MapSet.member?(libs, app) end)
      |> Enum.map(fn {app, parents} -> {app, Enum.sort(parents)} end)
      |> Enum.sort()

    {libs, excluded}
  end

  # Names of direct deps explicitly marked `only: :dev`/`:test` or
  # `runtime: false`, EXCEPT any the project re-declares in
  # `extra_applications` — that combination is how a build-time dep is opted
  # back into the runtime application list, and it must survive the subtraction.
  defp non_runtime_dep_names(config) do
    # extra_applications lives on the project module's application/0 callback,
    # NOT in Mix.Project.config/0 — reading it from config silently yields []
    # and subtracts the very libs this is meant to keep.
    kept =
      case Mix.Project.get() do
        nil ->
          MapSet.new()

        module ->
          if function_exported?(module, :application, 0) do
            module.application()
            |> Keyword.get(:extra_applications, [])
            |> Enum.map(&to_string/1)
            |> MapSet.new()
          else
            MapSet.new()
          end
      end

    config
    |> Keyword.get(:deps, [])
    |> Enum.flat_map(fn dep ->
      case dep_runtime_name(dep) do
        [] -> [to_string(elem(dep, 0))]
        _ -> []
      end
    end)
    |> MapSet.new()
    |> MapSet.difference(kept)
  end

  # Expand a set of lib names to include their transitive deps (`applications`
  # and `included_applications`), by reading each lib's .app file in the
  # build path. `frontier` holds the libs not read yet; an optional edge to an
  # app of `exclude` is recorded in `skipped` instead of followed.
  defp expand_runtime_libs(
         libs,
         frontier,
         build_path,
         exclude,
         optional_availability,
         skipped
       ) do
    {reached, skipped} =
      Enum.reduce(frontier, {[], skipped}, fn lib, {reached, skipped} ->
        {required, optional} =
          case app_files(Path.join([build_path, "lib", lib, "ebin"])) do
            [app_file | _] -> MobDev.OtpRequiredApps.split_app_dependencies(app_file)
            [] -> {[], []}
          end

        {excluded, candidates} = Enum.split_with(optional, &(&1 in exclude))

        followed =
          Enum.filter(candidates, fn app ->
            optional_app_available?(app, build_path, optional_availability)
          end)

        skipped =
          Enum.reduce(excluded, skipped, fn app, acc ->
            Map.update(acc, app, [lib], &[lib | &1])
          end)

        {required ++ followed ++ reached, skipped}
      end)

    new_libs = reached |> MapSet.new() |> MapSet.difference(libs)

    if MapSet.size(new_libs) == 0 do
      {libs, skipped}
    else
      expand_runtime_libs(
        MapSet.union(libs, new_libs),
        new_libs,
        build_path,
        exclude,
        optional_availability,
        skipped
      )
    end
  end

  defp optional_app_available?(_app, _build_path, :all), do: true

  defp optional_app_available?(app, build_path, {:compiled_or_bundled, bundled}) do
    MapSet.member?(bundled, app) or File.dir?(Path.join([build_path, "lib", app, "ebin"]))
  end

  defp beam_files(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".beam"))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))

      {:error, _} ->
        []
    end
  end

  defp app_files(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".app"))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))

      {:error, _} ->
        []
    end
  end

  # Returns the app name as a string if this dep is a runtime dep, else [].
  defp dep_runtime_name(dep) do
    {app, opts} =
      case dep do
        {app, _version, opts} when is_list(opts) -> {app, opts}
        {app, opts} when is_list(opts) -> {app, opts}
        {app, _version} -> {app, []}
        app when is_atom(app) -> {app, []}
      end

    only = Keyword.get(opts, :only)
    runtime = Keyword.get(opts, :runtime, true)
    dev_only = only == :dev or only == [:dev] or (is_list(only) and only == [:dev])
    if dev_only or not runtime, do: [], else: [to_string(app)]
  end

  @doc """
  The line to print for `t:push_result/0`'s `not_reloaded` modules: what wasn't
  loaded, why, and `remedy` (how the user gets the new code running). The
  default remedy suits callers that only hot-load (`mix mob.push`,
  `mix mob.watch`); `MobDev.Deployer` also writes the BEAMs to the device and
  passes its own.
  """
  @spec not_reloaded_warning([module(), ...], String.t()) :: String.t()
  def not_reloaded_warning(modules, remedy \\ @hot_load_only_remedy) do
    "Not hot-loaded: #{Enum.map_join(modules, ", ", &inspect/1)}. A NIF module " <>
      "(or one whose on_load refused the reload) can't be replaced in a running app; " <>
      "the app keeps running the old version. " <> remedy
  end

  @doc false
  # Whether the BEAM calls erlang:load_nif/2 (on_load or not): that is what
  # makes reloading it into a running app unsafe. Read from the imports chunk,
  # ~50 ms for 1,500 BEAMs. A binary beam_lib can't parse is pushed as before.
  @spec loads_nif?(binary()) :: boolean()
  def loads_nif?(binary) do
    case :beam_lib.chunks(binary, [:imports]) do
      {:ok, {_module, [imports: imports]}} -> {:erlang, :load_nif, 2} in imports
      {:error, :beam_lib, _reason} -> false
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @doc false
  # Public for the peer-node tests, which push hand-built BEAMs.
  @spec push_beams([node()], [Path.t()]) :: push_result()
  def push_beams(_nodes, []), do: {0, [], []}

  def push_beams(nodes, beam_files) do
    results =
      Enum.map(beam_files, fn path ->
        module = beam_path_to_module(path)

        case File.read(path) do
          {:ok, binary} -> load_on_nodes(nodes, module, path, binary)
          {:error, reason} -> {:error, {module, reason}}
        end
      end)

    pushed = Enum.count(results, &match?(:ok, &1))
    failed = for {:error, pair} <- results, do: pair
    not_reloaded = for {:not_reloaded, module} <- results, do: module
    {pushed, failed, not_reloaded}
  end

  defp load_on_nodes(nodes, module, path, binary) do
    fname = String.to_charlist(path)
    nif? = loads_nif?(binary)
    outcomes = Enum.map(nodes, &{&1, load_on_node(&1, module, fname, binary, nif?)})
    errors = for {node, {:error, reason}} <- outcomes, do: {node, reason}

    cond do
      errors != [] -> {:error, {module, errors}}
      Enum.any?(outcomes, &match?({_, :not_reloaded}, &1)) -> {:not_reloaded, module}
      outcomes != [] and Enum.all?(outcomes, &match?({_, :unchanged}, &1)) -> :unchanged
      true -> :ok
    end
  end

  defp load_on_node(node, module, fname, binary, false = _nif?),
    do: load_binary(node, module, fname, binary)

  # A NIF module loads only where the app doesn't have it yet: there its
  # on_load runs the first load_nif, as at boot. Where the app runs the same
  # code there is nothing to do; where it runs other code, only a restart can
  # swap it (moduledoc).
  defp load_on_node(node, module, fname, binary, true = _nif?) do
    case loaded_md5(node, module) do
      :not_loaded -> first_nif_load(node, module, fname, binary)
      {:loaded, md5} -> if md5 == beam_md5(binary), do: :unchanged, else: :not_reloaded
      {:error, _} = error -> error
    end
  end

  defp beam_md5(binary) do
    {:ok, {_module, md5}} = :beam_lib.md5(binary)
    md5
  end

  # The app never had the module, so a failed on_load leaves no old version
  # running: the library is missing from the native build.
  defp first_nif_load(node, module, fname, binary) do
    case load_binary(node, module, fname, binary) do
      :not_reloaded -> {:error, nif_not_in_build()}
      other -> other
    end
  end

  defp load_binary(node, module, fname, binary) do
    case :rpc.call(node, :code, :load_binary, [module, fname, binary]) do
      {:module, ^module} -> :loaded
      # The new code was discarded and the old version is still current.
      {:error, :on_load_failure} -> :not_reloaded
      {:badrpc, reason} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp loaded_md5(node, module) do
    with {:file, _} <- :rpc.call(node, :code, :is_loaded, [module]),
         md5 when is_binary(md5) <- :rpc.call(node, module, :module_info, [:md5]) do
      {:loaded, md5}
    else
      false -> :not_loaded
      {:badrpc, reason} -> {:error, reason}
    end
  end

  defp beam_path_to_module(path) do
    path |> Path.basename(".beam") |> String.to_atom()
  end

  defp ensure_local_dist(cookie) do
    MobDev.NodeUtil.start_host_dist(nil, cookie)
  end
end
