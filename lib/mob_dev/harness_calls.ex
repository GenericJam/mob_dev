defmodule MobDev.HarnessCalls do
  @moduledoc """
  Finds app code that calls a test-harness NIF, so `mix mob.release` can refuse
  to build it (MOB-517).

  The harness NIFs (`:mob_nif.tap_xy/2`, `ui_tree/0`, ...) exist for `Mob.Test`
  and are gone from release builds: iOS compiles them out, so a call raises, and
  Android's release build answers `{:error, :not_loaded}`. Every dev build has
  them, so an app that calls one works in every `mix mob.deploy` test and fails
  only once shipped. ChoirCoach's TestFlight builds quit on launch that way.

  mob lists the harness NIFs once, as the `-harness_nifs` attribute of
  `mob_nif`; this reads it from the app's compiled mob, without loading the
  module (its `on_load` needs the native library). The scan covers the app's own
  BEAMs (`Mix.Project.compile_path/0`), not its dependencies, where `Mob.Test`
  calls these by design; app code kept in a path dependency is not scanned
  either. It disassembles each module, so it finds remote calls and
  `&:mob_nif.f/a` captures, with the calling function and line; a call whose
  module or function is computed at runtime (`apply(mod, fun, args)`) is not
  seen.
  """

  @type nif :: {atom(), non_neg_integer()}
  @type call :: %{
          module: module(),
          function: nif(),
          file: String.t() | nil,
          line: non_neg_integer() | nil,
          nif: nif()
        }

  @doc """
  Raises `Mix.Error` when the app's own BEAMs call a harness NIF its `platform`
  (`:ios` or `:android`) release doesn't ship. `cfg` is the app's mob_dev config:
  `ios_release_screenshot: true` ships `screenshot/3` in an iOS release.

  Prints a notice and returns `:ok` when the app's mob predates the list.
  """
  @spec check!(:ios | :android, keyword()) :: :ok
  def check!(platform, cfg) do
    mob_nif = Path.join([Mix.Project.build_path(), "lib", "mob", "ebin", "mob_nif.beam"])

    unless File.regular?(mob_nif) do
      Mix.raise("mix mob.release: #{mob_nif} is missing; is :mob a dependency of this app?")
    end

    case harness_nifs(mob_nif) do
      {:ok, nifs} ->
        app_beams = Path.wildcard(Path.join(Mix.Project.compile_path(), "*.beam"))

        case find_calls(app_beams, MapSet.difference(nifs, shipped(platform, cfg))) do
          [] -> :ok
          calls -> Mix.raise(format_error(calls, platform))
        end

      :unlisted ->
        Mix.shell().info(
          "Note: this app's mob doesn't list its test-harness NIFs, so the release " <>
            "can't check the app for calls to them. Update mob to get the check."
        )
    end
  end

  @doc """
  The `-harness_nifs` attribute of the compiled `mob_nif` at `beam_path`, or
  `:unlisted` when it has none (a mob that predates it).
  """
  @spec harness_nifs(Path.t()) :: {:ok, MapSet.t(nif())} | :unlisted
  def harness_nifs(beam_path) do
    case :beam_lib.chunks(String.to_charlist(beam_path), [:attributes]) do
      {:ok, {:mob_nif, [attributes: attributes]}} ->
        case Keyword.get(attributes, :harness_nifs) do
          nil -> :unlisted
          nifs -> {:ok, MapSet.new(nifs)}
        end

      {:error, :beam_lib, reason} ->
        Mix.raise("mix mob.release: can't read #{beam_path}: #{inspect(reason)}")
    end
  end

  @doc """
  Harness NIFs a `platform` release ships after all: `screenshot/3` on iOS
  with `ios_release_screenshot: true` (`-DMOB_ENABLE_SCREENSHOT`). Android has
  no such opt-in.
  """
  @spec shipped(:ios | :android, keyword()) :: MapSet.t(nif())
  def shipped(:ios, cfg) do
    if cfg[:ios_release_screenshot], do: MapSet.new([{:screenshot, 3}]), else: MapSet.new()
  end

  def shipped(:android, _cfg), do: MapSet.new()

  @doc """
  Every call to, or capture of, one of `nifs` (as `:mob_nif` functions) in the
  BEAMs at `beam_paths`, in module, then line, order.
  """
  @spec find_calls([Path.t()], MapSet.t(nif())) :: [call()]
  def find_calls(beam_paths, nifs) do
    beam_paths
    |> Enum.flat_map(&module_calls(&1, nifs))
    |> Enum.sort_by(&{&1.module, &1.line || 0})
  end

  defp module_calls(beam_path, nifs) do
    case :beam_disasm.file(String.to_charlist(beam_path)) do
      {:beam_file, module, _exports, _attributes, _info, code} ->
        for {:function, name, arity, _entry, instructions} <- code,
            {location, nif} <- located_refs(instructions),
            MapSet.member?(nifs, nif),
            uniq: true do
          {file, line} = location || {nil, nil}

          %{
            module: module,
            function: source_function(name, arity),
            file: file,
            line: line,
            nif: nif
          }
        end

      {:error, :beam_lib, reason} ->
        Mix.raise("mix mob.release: can't read #{beam_path}: #{inspect(reason)}")
    end
  end

  # An anonymous function compiles to a function named `-outer/2-fun-0-`: name
  # the function it is written in.
  defp source_function(name, arity) do
    case Regex.run(~r{\A-(.+)/(\d+)-fun-\d+-\z}, Atom.to_string(name)) do
      [_, outer, outer_arity] ->
        source_function(String.to_existing_atom(outer), String.to_integer(outer_arity))

      nil ->
        {name, arity}
    end
  end

  # Every `:mob_nif` function a function's instructions name, with a source
  # location: for a call, the `line` instruction before it; for a capture, the
  # one after it, which is the call that takes the fun (the compiler loads the
  # literal before that call's `line`), else the one before. `nil` when the
  # compiler gave the code no line.
  defp located_refs(instructions) do
    {items, _} =
      Enum.map_reduce(instructions, nil, fn
        {:line, location}, _ -> {{:line, location(location)}, location(location)}
        instruction, previous -> {{:refs, previous, nif_refs(instruction, [])}, previous}
      end)

    items
    |> Enum.reverse()
    |> Enum.reduce({[], nil}, fn
      {:line, location}, {acc, _next} ->
        {acc, location}

      {:refs, previous, refs}, {acc, next} ->
        located =
          Enum.map(refs, fn
            {:call, nif} -> {previous, nif}
            {:capture, nif} -> {next || previous, nif}
          end)

        {located ++ acc, next}
    end)
    |> elem(0)
  end

  defp location([{:location, file, line}]), do: {to_string(file), line}
  defp location(_), do: nil

  # `:mob_nif` functions an instruction names: a call's `{:extfunc, m, f, a}`,
  # or an external fun inside a literal (`&:mob_nif.f/a`).
  defp nif_refs({:extfunc, :mob_nif, name, arity}, acc), do: [{:call, {name, arity}} | acc]

  defp nif_refs(fun, acc) when is_function(fun) do
    case {Function.info(fun, :type), :erlang.fun_info_mfa(fun)} do
      {{:type, :external}, {:mob_nif, name, arity}} -> [{:capture, {name, arity}} | acc]
      _ -> acc
    end
  end

  defp nif_refs(tuple, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.reduce(acc, &nif_refs/2)

  defp nif_refs([head | tail], acc), do: nif_refs(tail, nif_refs(head, acc))

  defp nif_refs(%{} = map, acc), do: map |> Map.to_list() |> nif_refs(acc)

  defp nif_refs(_other, acc), do: acc

  @doc "The error `check!/2` raises for `calls`."
  @spec format_error([call()], :ios | :android) :: String.t()
  def format_error(calls, platform) do
    lines =
      Enum.map_join(calls, "\n", fn %{module: module, function: {name, arity}} = call ->
        {nif, nif_arity} = call.nif
        where = if call.file, do: " (#{call.file}:#{call.line})", else: ""

        "    #{inspect(module)}.#{name}/#{arity}#{where} calls :mob_nif.#{nif}/#{nif_arity}"
      end)

    """
    mix mob.release: the app calls test-harness NIFs that #{platform_name(platform)} release builds don't have:

    #{lines}

    They exist for Mob.Test and work in every development build. In a release, \
    iOS compiles them out, so the call raises (in a screen's mount, that ends the \
    app on launch), and Android returns {:error, :not_loaded}. Remove the calls: \
    drive the app from tests with Mob.Test, and use public API in app code (the \
    screen size is Mob.Device.screen_info/0).\
    """
  end

  defp platform_name(:ios), do: "iOS"
  defp platform_name(:android), do: "Android"
end
