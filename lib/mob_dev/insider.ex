defmodule MobDev.Insider do
  @moduledoc """
  The pure kernel of `mix mob.insider`: which running nodes belong to the
  project, which one a command targets, the `insider-lab live` argument list,
  and the text the task prints. The task does the I/O (EPMD, the cookie file,
  running the escript) around it.

  Insider (https://hexdocs.pm/insider) observes a running BEAM for coding
  agents; its CLI `insider-lab` (Hex package `insider_lab`) reaches a node by
  name with a cookie file. It accepts only nodes on this machine, so the
  targets are the project's nodes in the Mac's EPMD: iOS simulators, and
  Android emulators and phones once `mix mob.connect --no-iex` set up their
  tunnels. A physical iPhone's node is named after the phone's IP, which
  insider-lab refuses.
  """

  alias MobDev.Device

  @escript "insider-lab"

  # Operations that never take a target: they run in the observer alone.
  @targetless ~w(help report)

  @typedoc "What `mix mob.insider` was asked to do."
  @type request :: %{
          operation: String.t() | nil,
          node: String.t() | nil,
          devices: [String.t()],
          rest: [String.t()]
        }

  @typedoc """
  Where `insider-lab` is: on PATH, only in Mix's escripts directory (runnable,
  but a pasted `insider-lab` command won't find it), or nowhere.
  """
  @type escript_location :: {:on_path, String.t()} | {:off_path, String.t()} | :missing

  @doc """
  Finds `insider-lab`: on PATH first, then in `escripts_dir`, where
  `mix escript.install` puts it. `find` and `exists?` default to
  `System.find_executable/1` and `File.regular?/1`.
  """
  @spec locate_escript(String.t(), (String.t() -> String.t() | nil), (String.t() -> boolean())) ::
          escript_location()
  def locate_escript(
        escripts_dir,
        find \\ &System.find_executable/1,
        exists? \\ &File.regular?/1
      ) do
    installed = Path.join(escripts_dir, @escript)

    cond do
      path = find.(@escript) -> {:on_path, path}
      exists?.(installed) -> {:off_path, installed}
      true -> :missing
    end
  end

  @doc """
  Whether the request runs on a node. `help` and `report` never do; `reports`
  does only when `--node` or `--device` names one (insider-lab then also copies
  that node's report queue); every other operation does. Without a target the
  task passes the operation to `insider-lab live` as given, without looking for
  a node or adding `--node`/`--cookie-file`.
  """
  @spec targets_node?(request()) :: boolean()
  def targets_node?(%{operation: operation}) when operation in @targetless, do: false

  def targets_node?(%{operation: "reports"} = request),
    do: request.node != nil or request.devices != []

  def targets_node?(_request), do: true

  @doc """
  Splits the task's arguments into its own selectors and what goes to
  `insider-lab live`.

  `--node NAME` and `--device PATTERN` (`-d`, repeatable) are taken from
  anywhere before a `--`, in both the `--opt value` and `--opt=value` forms;
  `--node` is the same option insider-lab takes, and the task passes the
  selected node on. Everything else is passed through in order, except the
  first argument, which is the operation. After `--` every argument is passed
  through as is.

  Arguments with no operation before them (`--timeout-ms 10000 capabilities`)
  are an error: insider-lab's flags go after the operation.
  """
  @spec parse_args([String.t()]) :: {:ok, request()} | {:error, String.t()}
  def parse_args(args) when is_list(args) do
    with {:ok, acc} <- take_selectors(args, %{node: nil, devices: [], rest: []}) do
      case Enum.reverse(acc.rest) do
        ["-" <> _ = flag | _] ->
          {:error,
           "#{flag} comes before the operation. Usage: mix mob.insider " <>
             "[--node NODE | --device PATTERN] OPERATION [insider-lab args...] " <>
             "(see mix help mob.insider)"}

        [operation | rest] ->
          {:ok, request(operation, acc, rest)}

        [] ->
          {:ok, request(nil, acc, [])}
      end
    end
  end

  defp request(operation, acc, rest),
    do: %{operation: operation, node: acc.node, devices: Enum.reverse(acc.devices), rest: rest}

  defp take_selectors([], acc), do: {:ok, acc}
  defp take_selectors(["--" | tail], acc), do: {:ok, %{acc | rest: Enum.reverse(tail, acc.rest)}}

  defp take_selectors(["--node=" <> node | tail], acc), do: put_node(node, tail, acc)
  defp take_selectors(["--node", node | tail], acc), do: put_node(node, tail, acc)
  defp take_selectors(["--device=" <> pattern | tail], acc), do: put_device(pattern, tail, acc)

  defp take_selectors([flag, pattern | tail], acc) when flag in ["--device", "-d"],
    do: put_device(pattern, tail, acc)

  defp take_selectors([flag], _acc) when flag in ["--node", "--device", "-d"],
    do: {:error, "#{flag} needs a value"}

  defp take_selectors([arg | tail], acc),
    do: take_selectors(tail, %{acc | rest: [arg | acc.rest]})

  defp put_node(node, _tail, %{node: previous}) when previous != nil and previous != node,
    do: {:error, "--node given twice (#{previous}, #{node})"}

  defp put_node("", _tail, _acc), do: {:error, "--node needs a value"}
  defp put_node(node, tail, acc), do: take_selectors(tail, %{acc | node: node})

  defp put_device("", _tail, _acc), do: {:error, "--device needs a value"}

  defp put_device(pattern, tail, acc),
    do: take_selectors(tail, %{acc | devices: [pattern | acc.devices]})

  @doc """
  The project's nodes among the Mac's EPMD entries (`MobDev.Tunnel.epmd_names/0`),
  as full node names at `127.0.0.1`, sorted.

  An entry is the project's when it is `<app>_ios` or `<app>_ios_<suffix>`
  with a simulator's suffix (`Device.ios_simulator_suffix_pattern/0`), or
  `<app>_android` or `<app>_android_<suffix>` with an Android serial's suffix
  (lowercase letters, digits, `_`). Another app's node never matches,
  including one whose name merely starts with this app's (`<app>_extra_ios`).
  """
  @spec app_nodes([{String.t(), pos_integer()}], atom() | String.t()) :: [String.t()]
  def app_nodes(epmd_names, app) do
    pattern =
      Regex.compile!(
        "\\A#{Regex.escape(to_string(app))}_" <>
          "(ios(_#{Device.ios_simulator_suffix_pattern()})?|android(_[a-z0-9_]+)?)\\z"
      )

    epmd_names
    |> Enum.map(fn {name, _port} -> name end)
    |> Enum.filter(&Regex.match?(pattern, &1))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&(&1 <> "@127.0.0.1"))
  end

  @doc """
  Narrows `nodes` to those matching any `--device` pattern; all of them
  without one.

  A pattern matches when it is part of the node name once both are lowercased
  with every run of other characters than letters and digits read as `_`:
  `emulator-5554` matches `my_app_android_emulator_5554@127.0.0.1`, and a
  simulator's UDID prefix (`D134E7BC`) matches `my_app_ios_d134e7bc@127.0.0.1`.
  """
  @spec filter_devices([String.t()], [String.t()]) :: [String.t()]
  def filter_devices(nodes, []), do: nodes

  def filter_devices(nodes, patterns) do
    patterns = Enum.map(patterns, &normalize/1)

    Enum.filter(nodes, fn node ->
      node = normalize(node)
      Enum.any?(patterns, &String.contains?(node, &1))
    end)
  end

  defp normalize(text) do
    text
    |> String.downcase()
    |> String.replace(Regex.compile!("[^a-z0-9]+"), "_")
  end

  @doc """
  The node one command targets: `--node` as given, otherwise the only node
  left after `--device`. `{:error, :none}` when nothing is left,
  `{:error, {:ambiguous, nodes}}` when several are.
  """
  @spec select_node(request(), [String.t()]) ::
          {:ok, String.t()} | {:error, :none | {:ambiguous, [String.t(), ...]}}
  def select_node(%{node: node}, _nodes) when is_binary(node), do: {:ok, node}

  def select_node(%{devices: devices}, nodes) do
    case filter_devices(nodes, devices) do
      [node] -> {:ok, node}
      [] -> {:error, :none}
      several -> {:error, {:ambiguous, several}}
    end
  end

  @doc """
  The `insider-lab` arguments for `operation` on `node`, with `rest` after the
  target. Without a node (`targets_node?/1` false) there is no target.

  `reports` takes subcommands (`reports submit`), which insider-lab expects
  before any flag: the leading positional arguments of `rest` stay right after
  the operation and the target follows them.
  """
  @spec command(String.t(), String.t() | nil, String.t() | nil, [String.t()]) :: [String.t()]
  def command(operation, nil, _cookie_file, rest), do: ["live", operation | rest]

  def command("reports", node, cookie_file, rest) do
    {subcommands, flags} = Enum.split_while(rest, &(not String.starts_with?(&1, "-")))
    ["live", "reports" | subcommands] ++ ["--node", node, "--cookie-file", cookie_file | flags]
  end

  def command(operation, node, cookie_file, rest),
    do: ["live", operation, "--node", node, "--cookie-file", cookie_file | rest]

  @doc """
  What `mix mob.insider` prints without an operation: the `N=(...)` target
  line for each node, then the core `insider-lab live` commands on `"${N[@]}"`.
  When `insider-lab` is not on PATH (`locate_escript/1`), how to put it there
  follows (`escripts_dir` is Mix's escripts directory).
  """
  @spec overview([String.t(), ...], String.t(), escript_location(), String.t()) :: String.t()
  def overview([_ | _] = nodes, cookie_file, escript, escripts_dir) do
    targets =
      Enum.map_join(nodes, "\n", fn node ->
        "    N=(--node #{shell_quote(node)} --cookie-file #{shell_quote(cookie_file)})"
      end)

    choose =
      case nodes do
        [_] -> ""
        _ -> "\nSet N to the line for the node to observe.\n"
      end

    """
    Insider (https://hexdocs.pm/insider) observes the running app for you: Logger
    events, crash and supervisor reports, telemetry, VM and process samples.
    The app needs no dependency or config: mob_dev marks builds deployed with
    `mix mob.deploy` as development, and `mix mob.release` builds as production,
    which Insider refuses.

    Running nodes of this app:

    #{targets}
    #{choose}
    Core commands:

        insider-lab live capabilities "${N[@]}" --load    # first contact; runtime.allowed must be true
        insider-lab live welcome "${N[@]}"                # the target's quick start and recipes
        insider-lab live start "${N[@]}" --component logger   # prints the session id
        insider-lab live mark "${N[@]}" --session SESSION_ID --label 'about to tap Save'
        insider-lab live digest "${N[@]}" --session SESSION_ID --since-mark --human
        insider-lab live events "${N[@]}" --session SESSION_ID --cursor 0 --format compact
        insider-lab live stop "${N[@]}" --session SESSION_ID

    Or let mob_dev fill in the target: mix mob.insider OPERATION [insider-lab args...]
    (--node NODE or --device PATTERN when several nodes run), e.g.

        mix mob.insider capabilities --load
    """ <> install_note(escript, escripts_dir)
  end

  defp install_note({:on_path, _path}, _escripts_dir), do: ""

  defp install_note({:off_path, path}, escripts_dir) do
    """

    #{path} is installed but not on PATH, so the commands above won't find it:

        export PATH="#{escripts_dir}:$PATH"
    """
  end

  defp install_note(:missing, escripts_dir),
    do: "\n" <> missing_escript_message(escripts_dir) <> "\n"

  @doc "How to install `insider-lab` when it is neither on PATH nor in `escripts_dir`."
  @spec missing_escript_message(String.t()) :: String.t()
  def missing_escript_message(escripts_dir) do
    """
    #{@escript} is not installed. Install Insider's CLI and put Mix's escripts directory on PATH:

        mix escript.install hex insider_lab
        export PATH="#{escripts_dir}:$PATH"\
    """
  end

  @doc """
  The EPMD names that start with `<app>_` but aren't the project's nodes by
  `app_nodes/2`'s rule, as full node names: most likely the app deployed with
  a custom suffix (`mix mob.deploy --node-suffix`). Shown when no node is found,
  for `--node`.
  """
  @spec near_misses([{String.t(), pos_integer()}], atom() | String.t()) :: [String.t()]
  def near_misses(epmd_names, app) do
    matched = app_nodes(epmd_names, app)

    epmd_names
    |> Enum.map(fn {name, _port} -> name <> "@127.0.0.1" end)
    |> Enum.filter(&String.starts_with?(&1, "#{app}_"))
    |> Enum.reject(&(&1 in matched))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  What to say when no node of `app` is in the Mac's EPMD, or none matches
  `--device`. Android nodes register there only through the tunnels
  `mix mob.connect --no-iex` sets up, and a physical iPhone's node never does.
  A node with a custom suffix isn't recognised: `near` (`near_misses/2`) lists
  the candidates, to pass as `--node`.
  """
  @spec no_nodes_message(atom() | String.t(), [String.t()], [String.t()], [String.t()]) ::
          String.t()
  def no_nodes_message(app, nodes, devices, near)

  def no_nodes_message(app, [], _devices, near) do
    """
    No running node of #{app} is registered in this Mac's EPMD (`epmd -names`).

      * iOS simulator: start the app (`mix mob.deploy --native --ios` the first time).
      * Android emulator or phone: start the app, then run `mix mob.connect --no-iex`:
        its node registers here only through the adb tunnels that sets up.
      * Physical iPhone: not supported. Its node is named after the phone's IP,
        and insider-lab observes only nodes on this machine.
      * Deployed with a custom node suffix (`mix mob.deploy --node-suffix`)? Such a
        node isn't recognised: pass it as --node NAME@127.0.0.1.\
    """ <> near_note(near)
  end

  def no_nodes_message(_app, nodes, devices, _near) do
    "No running node matches --device #{Enum.join(devices, ", ")}. Running nodes:\n" <>
      node_list(nodes)
  end

  defp near_note([]), do: ""

  defp near_note(near) do
    "\n\nRegistered names that start with the app's (pass one as --node):\n" <> node_list(near)
  end

  @doc "What to say when several nodes run and none was chosen."
  @spec ambiguous_message([String.t(), ...]) :: String.t()
  def ambiguous_message(nodes) do
    "Several nodes of this app are running; choose one with --node NODE or --device PATTERN:\n" <>
      node_list(nodes)
  end

  defp node_list(nodes), do: Enum.map_join(nodes, "\n", &"  #{&1}")

  # Node names and the cookie path have no quotes in practice; quote anyway so
  # a home directory with a space still pastes as one word.
  defp shell_quote(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"
end
