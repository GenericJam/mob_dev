defmodule MobDev.Plugin.Validator do
  @moduledoc """
  Validates plugin manifests, in two stages (see [`MOB_PLUGINS.md`](https://github.com/GenericJam/mob/blob/master/MOB_PLUGINS.md)).

  **Single-plugin** (`validate_plugin/3`, behind `mix mob.validate_plugin`): a
  plugin author's pre-publish check — required fields, referenced files exist,
  `mob_version` satisfied by the installed mob, plus advisory warnings.

  **Cross-plugin** (`cross_validate/1`, run by mob_dev when activating): the
  collision checks that only make sense across the *set* of activated plugins —
  no two may claim the same component atom, screen route, or migration namespace.

  Every result is `%{errors: [...], warnings: [...]}`. Errors fail loud;
  warnings are advisory. Both stages are pure given their inputs (the only I/O
  is `File.exists?/1` for path checks, isolated in `validate_plugin/3`).
  """

  alias MobDev.Plugin.{Manifest, Merge}

  @type result :: %{errors: [String.t()], warnings: [String.t()]}

  @doc """
  Collects the file paths a manifest references, relative to the plugin root.

  Pure. Covers the concrete file declarations (`nifs.native_dir`,
  `android.bridge_kt`, `android.jni_source`, `ios.swift_files`). Component
  `view_module`/`composable` are type/function names, not paths, so they are
  not included here.
  """
  @spec referenced_paths(map() | nil) :: [String.t()]
  def referenced_paths(nil), do: []

  def referenced_paths(manifest) when is_map(manifest) do
    nif_dirs = for n <- Map.get(manifest, :nifs, []), is_map(n), do: n[:native_dir]
    android = Map.get(manifest, :android, %{})
    ios = Map.get(manifest, :ios, %{})

    [
      nif_dirs,
      [android[:bridge_kt], android[:jni_source]],
      List.wrap(android[:res_files]),
      List.wrap(ios[:swift_files])
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Single-plugin validation, run from the plugin's own project directory.

  `installed_mob_version` is the version of `:mob` resolved in the plugin's
  deps (a string), or `nil` to skip the compatibility check.
  """
  @spec validate_plugin(map() | nil, Path.t(), String.t() | nil) :: result()
  def validate_plugin(manifest, plugin_dir, installed_mob_version \\ nil) do
    %{errors: structural_errors(manifest), warnings: []}
    |> add_path_errors(manifest, plugin_dir)
    |> add_mob_version_error(manifest, installed_mob_version)
    |> add_nif_module_errors(manifest)
    |> add_swift_struct_errors(manifest)
    |> add_swift_init_errors(manifest)
    |> add_composable_errors(manifest)
    |> add_swift_import_errors(manifest, plugin_dir)
    |> add_android_permission_errors(manifest, plugin_dir)
    |> add_warnings(manifest)
    |> add_swift_send_warnings(manifest, plugin_dir)
  end

  # iOS frameworks the host always links — a plugin doesn't have to redeclare
  # these in its `ios.frameworks`. Mirrors the `frameworks_base` array in
  # mob_new's iOS build.zig.eex (UIKit/Foundation/CoreGraphics/QuartzCore/SwiftUI).
  # Accelerate is added when MLX is active, but plugin manifests don't know
  # about the host's MLX configuration, so we treat it as always-allowed at
  # validate time (an undeclared import will still surface in the host's link
  # step when MLX isn't on — the failure mode the validator can't pre-empt).
  @ios_base_frameworks ~w(UIKit Foundation CoreGraphics QuartzCore SwiftUI Accelerate)

  @doc """
  Verifies every `import X` in the plugin's Swift sources resolves to either
  a base iOS framework or one declared in `manifest.ios.frameworks`.

  See [`MOB_PLUGIN_SECURITY.md`](https://github.com/GenericJam/mob/blob/master/MOB_PLUGIN_SECURITY.md) (Layer 2 — capability enforcement at compile
  time): the manifest is the contract; the plugin's source cannot reach for a
  framework that isn't manifest-declared. Catches drift at validate time
  rather than at link time, where the error points at the linker invocation
  and not at the manifest that produced it.

  Returns a list of error strings (empty when the manifest passes). Skips
  plugins with no `ios.swift_files`. Files referenced by the manifest but
  missing on disk are flagged by `add_path_errors/3`, not here — this check
  only opens files that exist.
  """
  @spec validate_swift_imports(map() | nil, Path.t()) :: [String.t()]
  def validate_swift_imports(nil, _plugin_dir), do: []

  def validate_swift_imports(manifest, plugin_dir) when is_map(manifest) do
    declared = MapSet.new(@ios_base_frameworks ++ declared_ios_frameworks(manifest))

    for rel <- declared_swift_files(manifest),
        abs = Path.join(plugin_dir, rel),
        File.exists?(abs),
        framework <- imported_frameworks(abs),
        not MapSet.member?(declared, framework) do
      ~s(iOS framework "#{framework}" imported by #{rel} but not declared in ) <>
        "manifest.ios.frameworks — add it to the manifest"
    end
  end

  @doc """
  Activation-time capability check across every activated plugin.

  `plugins` is the `MobDev.Plugin.activated/0` shape — a list of
  `{plugin_dir, manifest}` pairs. For each plugin, runs
  `validate_swift_imports/2` and `validate_android_permissions/2` and
  returns the flattened error list, each entry prefixed with the
  plugin's `:name` so the user can tell which plugin tripped.

  Empty list means every activated plugin's source matches its manifest's
  declared capability surface. The build hooks this into iOS + Android
  builds via `raise_on_capability_drift!/1`, which raises a `Mix.raise/1`
  with the full list when any drift is found.
  """
  @spec activated_capability_errors([{Path.t(), map() | nil}]) :: [String.t()]
  def activated_capability_errors(plugins) do
    for {dir, manifest} <- plugins,
        is_map(manifest),
        err <-
          validate_swift_imports(manifest, dir) ++ validate_android_permissions(manifest, dir) do
      prefix_with_plugin_name(manifest, err)
    end
  end

  @doc """
  Runs `activated_capability_errors/1` and raises a `Mix.raise/1` (with a
  user-readable bullet list) when any plugin's source references a
  capability not in its manifest. No-op when every plugin is clean.

  Lives in the validator (not NativeBuild) so the iOS-sim and iOS-device
  build paths can both call it as a one-liner, and so it stays unit-testable.

  Also runs the Phase 2 signature gate
  (`MobDev.Plugin.SignatureGate.raise_on_signature_drift!/1`) at the top
  — fails fast on a tampered or untrusted plugin before any capability
  analysis runs. The unsigned-plugin banner is printed afterwards so it
  surfaces on every successful invocation.
  """
  @spec raise_on_capability_drift!([{Path.t(), map() | nil}]) :: :ok
  def raise_on_capability_drift!(plugins) do
    MobDev.Plugin.SignatureGate.raise_on_signature_drift!(plugins)
    MobDev.Plugin.SignatureGate.maybe_print_unsafe_banner(plugins)

    case activated_capability_errors(plugins) do
      [] ->
        :ok

      errors ->
        bullets = Enum.map_join(errors, "\n", &"  - #{&1}")

        Mix.raise(
          "plugin capability check failed — undeclared framework or permission " <>
            "in an activated plugin (see Layer 2 of " <>
            "https://github.com/GenericJam/mob/blob/master/MOB_PLUGIN_SECURITY.md):\n" <> bullets
        )
    end
  end

  defp prefix_with_plugin_name(manifest, err) do
    case manifest[:name] do
      name when is_atom(name) and not is_nil(name) -> "[#{name}] #{err}"
      _ -> err
    end
  end

  @doc """
  Verifies every `<uses-permission android:name="X"/>` declared in
  AndroidManifest.xml fragments under the plugin's tree appears in
  `manifest.android.permissions`.

  Scope (deliberate): scans `priv/native/android/**/*.xml` for
  `<uses-permission/>` entries — declarations the plugin author explicitly
  wrote. Does not attempt to infer permissions from Kotlin/Java API usage
  (the static-analysis rabbit hole [`MOB_PLUGIN_SECURITY.md`](https://github.com/GenericJam/mob/blob/master/MOB_PLUGIN_SECURITY.md) warns against).
  Returns `[]` when the plugin ships no AndroidManifest fragment.
  """
  @spec validate_android_permissions(map() | nil, Path.t()) :: [String.t()]
  def validate_android_permissions(nil, _plugin_dir), do: []

  def validate_android_permissions(manifest, plugin_dir) when is_map(manifest) do
    declared = MapSet.new(declared_android_permissions(manifest))

    for {rel, found} <- android_manifest_permissions(plugin_dir),
        permission <- found,
        not MapSet.member?(declared, permission) do
      ~s(Android permission "#{permission}" referenced in #{rel} but not declared in ) <>
        "manifest.android.permissions — add it to the manifest"
    end
  end

  @doc """
  Cross-plugin collision validation across the activated set.

  `plugins` is a list of `{name, manifest}` for the activated plugins (tier-0
  no-manifest plugins, i.e. `manifest == nil`, contribute nothing and are
  ignored). The first element identifies the plugin in error messages: a
  plugin directory (as `MobDev.Plugin.activated/0` returns) is reported as its
  `priv/mob_plugin.exs` path, anything else via `inspect/1`.

  Options:
    * `:host_plist_keys` — the keys the host's own `ios/Info.plist` sets. For a
      scalar value the host's wins over every plugin's (plugin keys only fill
      gaps), so two plugins declaring one of these keys is not a conflict:
      neither value lands. A key any plugin declares as an array still
      conflicts: arrays merge into the host's array instead of yielding to it.

  A privacy usage description (`Manifest.usage_description_key?/1`) that every
  declaring plugin gives as a string is never a conflict either:
  `Merge.plist_keys/1` combines the sentences, so no plugin's reason is lost
  (`combined_usage_descriptions/1`).
  """
  @spec cross_validate([{atom() | Path.t(), map() | nil}], keyword()) :: result()
  def cross_validate(plugins, opts \\ []) do
    owned = for {owner, m} <- plugins, is_map(m), do: {manifest_location(owner), m}

    exempt =
      owned
      |> exempt_plist_keys(Keyword.get(opts, :host_plist_keys, []))
      |> MapSet.union(combinable_plist_keys(owned))

    errors =
      for {gatherer, {:collision, checks}} <- conflict_surface(),
          {label, extractor} <- checks,
          extractor = exempting(gatherer, extractor, exempt),
          error <- collisions(owned, extractor, label),
          do: error

    %{errors: errors, warnings: []}
  end

  # Host keys every plugin declares as a scalar. One array declaration anywhere
  # keeps the key a collision: arrays merge into the host's array, so a later
  # plugin's value (array or scalar) would silently drop an earlier one's array.
  defp exempt_plist_keys(owned, host_keys) do
    array_keys =
      for {key, value} <- plist_declarations(owned), is_list(value), into: MapSet.new(), do: key

    host_keys |> MapSet.new(&to_string/1) |> MapSet.difference(array_keys)
  end

  # Usage-description keys whose every declaration is a string: Merge combines them.
  defp combinable_plist_keys(owned) do
    owned
    |> plist_declarations()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {key, values} ->
      Manifest.usage_description_key?(key) and Enum.all?(values, &is_binary/1)
    end)
    |> MapSet.new(&elem(&1, 0))
  end

  defp plist_declarations(owned) do
    for {_, m} <- owned,
        keys = get_in(m, [:ios, :plist_keys]),
        is_map(keys),
        {key, value} <- keys,
        do: {to_string(key), value}
  end

  defp exempting(:plist_keys, extractor, exempt) do
    fn manifest -> Enum.reject(extractor.(manifest), &(&1 in exempt)) end
  end

  defp exempting(_gatherer, extractor, _host_keys), do: extractor

  @doc """
  The usage descriptions `Merge.plist_keys/1` combines from more than one
  plugin, as `{key, plugin names}` sorted by key: keys at least two plugins
  declare with different strings. Used to tell the host that its permission
  prompt text was put together from several plugins and how to word it itself.
  """
  @spec combined_usage_descriptions([{atom() | Path.t(), map() | nil}]) ::
          [{String.t(), [String.t()]}]
  def combined_usage_descriptions(plugins) do
    owned = for {owner, m} <- plugins, is_map(m), do: {owner, m}
    combinable = combinable_plist_keys(owned)

    for {owner, m} <- owned,
        {key, value} <- plist_declarations([{owner, m}]),
        key in combinable,
        text = String.trim(value),
        text != "" do
      {key, {plugin_name(owner, m), text}}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_key, decls} -> match?([_, _ | _], Enum.uniq_by(decls, &elem(&1, 1))) end)
    |> Enum.map(fn {key, decls} -> {key, decls |> Enum.map(&elem(&1, 0)) |> Enum.uniq()} end)
    |> Enum.sort()
  end

  defp plugin_name(_owner, %{name: name}) when is_atom(name) and not is_nil(name),
    do: to_string(name)

  defp plugin_name(owner, _manifest) when is_binary(owner), do: Path.basename(owner)
  defp plugin_name(owner, _manifest), do: inspect(owner)

  @doc """
  Runs `cross_validate/2` over the activated `{plugin_dir, manifest}` pairs and
  `Mix.raise/1`s on any collision, so a native build stops before codegen
  instead of letting one plugin's registration silently overwrite another's.
  Info.plist keys the project's own `ios/Info.plist` already sets are exempt
  (the project's value wins; see `cross_validate/2`).
  """
  @spec raise_on_cross_plugin_conflicts!([{Path.t(), map() | nil}]) :: :ok
  def raise_on_cross_plugin_conflicts!(plugins) do
    case cross_validate(plugins, host_plist_keys: host_plist_keys("ios/Info.plist")) do
      %{errors: []} ->
        :ok

      %{errors: errors} ->
        Mix.raise(
          "activated plugins conflict — remove one from `config :mob, :plugins` in " <>
            "mob.exs or fix the manifests:\n" <>
            Enum.map_join(errors, "\n", &"  - #{&1}") <> plist_hint(errors)
        )
    end
  end

  defp plist_hint(errors) do
    if Enum.any?(errors, &(&1 =~ "iOS Info.plist key")) do
      "\nAn Info.plist key every plugin declares as a scalar (not an array) is not a " <>
        "conflict once the project's own ios/Info.plist sets it: its value wins."
    else
      ""
    end
  end

  @doc """
  The top-level keys an Info.plist sets (`[]` when the file is absent or
  unparseable, which keeps every collision an error). The XML is parsed
  structurally (`MobDev.IosLayoutPlist.top_level_keys/1`); a binary plist is
  converted with `plutil` first when it is available.
  """
  @spec host_plist_keys(Path.t()) :: [String.t()]
  def host_plist_keys(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, xml} <- plist_xml(raw, path),
         {:ok, keys} <- MobDev.IosLayoutPlist.top_level_keys(xml) do
      keys
    else
      _ -> []
    end
  end

  defp plist_xml("bplist" <> _, path) do
    with exe when is_binary(exe) <- System.find_executable("plutil"),
         {xml, 0} <- System.cmd(exe, ["-convert", "xml1", "-o", "-", path]) do
      {:ok, xml}
    else
      _ -> :error
    end
  end

  defp plist_xml(xml, _path), do: {:ok, xml}

  defp manifest_location(dir) when is_binary(dir), do: Path.join([dir, "priv", "mob_plugin.exs"])
  defp manifest_location(other), do: inspect(other)

  @doc """
  The cross-plugin **conflict surface**: every `MobDev.Plugin.Merge` gatherer
  (each combines N plugins' manifest contributions into one space) classified by
  what happens when two plugins clash. The map is keyed by the Merge gatherer
  name, and `conflict_surface_test` asserts it covers **every** public gatherer —
  so a new shared-resource field can't be added without classifying its conflict
  behavior here (the systematic guarantee that multiples compose safely).

  Kinds:
    * `{:collision, [{label, extractor}]}` — two plugins contributing the same
      value is a build error. `extractor` returns the values one manifest claims.
    * `{:namespaced, reason}` — per-plugin namespaced; no cross-plugin collision.
    * `{:union, reason}` — set-union semantics; duplicates are harmless.
    * `{:build_time, reason}` — collision is caught later in the native build
      (e.g. font/migration planners in `MobDev.Plugin.Assets`), not here.
    * `{:derived, reason}` — returns values derived from another classified field;
      introduces no new namespace of its own.
  """
  @spec conflict_surface() :: %{atom() => tuple()}
  def conflict_surface do
    %{
      screens: {:collision, [{"screen route (screens.default_route)", &screen_routes/1}]},
      ui_components:
        {:collision,
         [
           {"component atom (ui_components.atom)", &component_atoms/1},
           {"iOS native view key (ui_components.ios.view_module)", &component_view_modules/1},
           {"Android native view key (ui_components.android.composable/fallback)",
            &component_android_view_modules/1}
         ]},
      migrations: {:collision, [{"migration repo_namespace", &repo_namespaces/1}]},
      nifs: {:collision, [{"NIF module (nifs.module)", &nif_modules/1}]},
      static_archives:
        {:collision, [{"cpp_archive init symbol (nifs.nm_symbol)", &archive_nm_symbols/1}]},
      swift_files:
        {:collision, [{"iOS Swift source basename (ios.swift_files)", &swift_basenames/1}]},
      jni_sources:
        {:collision, [{"Android JNI source basename (android.jni_source)", &jni_basenames/1}]},
      bridge_classes:
        {:collision, [{"Android bridge class (android.bridge_class)", &bridge_class_names/1}]},
      android_manifest_snippets:
        {:collision,
         [
           {"AndroidManifest component (android.manifest_application_snippets android:name)",
            &manifest_component_names/1}
         ]},
      android_res_files:
        {:collision, [{"Android res destination (android.res_files)", &res_file_dests/1}]},
      plist_keys: {:collision, [{"iOS Info.plist key (ios.plist_keys)", &plist_key_names/1}]},
      lifecycle:
        {:collision, [{"supervised worker (lifecycle.supervised)", &supervised_workers/1}]},
      notification_handlers:
        {:collision,
         [{"notification match (notifications.handlers.match)", &notification_matches/1}]},
      default_font:
        {:collision,
         [
           {"plugin default_font declaration — only one plugin may set it (see MOB_FONTS.md); the host's own Mob.Theme.set/1 or an activated style package's theme always outranks any plugin's, so this only fires when two CAPABILITY plugins both suggest one",
            &default_font_declared/1}
         ]},
      # ── non-colliding (documented; no check needed) ───────────────────────
      settings: {:namespaced, "settings stored under a per-plugin key in Mob.State"},
      assets:
        {:build_time,
         "fonts: build-time collision planner (Assets.plan_*_font_*); images: per-plugin path"},
      android_permissions: {:union, "Android permissions are set-unioned"},
      host_requirements:
        {:union, "informational host-app obligations, printed by the build; duplicates harmless"},
      gradle_deps: {:union, "Gradle deps are set-unioned"},
      ios_frameworks: {:union, "iOS frameworks are set-unioned"},
      bridge_kt_sources: {:derived, "Kotlin source paths; collision guarded via bridge_classes"},
      android_sources: {:derived, "bridge_kt + jni_source + nif dirs; guarded via their sources"},
      nif_sources: {:derived, "C/ObjC source paths derived from nifs (guarded via nifs.module)"},
      zig_nif_sources: {:derived, "zig source paths derived from nifs (guarded via nifs.module)"}
    }
  end

  # ── single-plugin checks ──────────────────────────────────────────────────

  defp structural_errors(manifest) do
    case Manifest.validate(manifest) do
      {:ok, _} -> []
      {:error, errs} -> errs
    end
  end

  defp add_path_errors(result, manifest, plugin_dir) do
    missing =
      manifest
      |> referenced_paths()
      |> Enum.reject(&File.exists?(Path.join(plugin_dir, &1)))
      |> Enum.map(&"declared path does not exist: #{&1}")

    %{result | errors: result.errors ++ missing}
  end

  defp add_mob_version_error(result, %{mob_version: req}, installed)
       when is_binary(req) and is_binary(installed) do
    case Version.parse_requirement(req) do
      {:ok, _} ->
        if Version.match?(installed, req) do
          result
        else
          err = "installed :mob #{installed} does not satisfy mob_version #{inspect(req)}"
          %{result | errors: result.errors ++ [err]}
        end

      :error ->
        # The bad-requirement string is already reported by structural validation.
        result
    end
  end

  defp add_mob_version_error(result, _manifest, _installed), do: result

  # `nif :module` is the Erlang module name used by ERL_NIF_INIT both as the
  # registered module atom and as the prefix of the static-init symbol
  # (`<module>_nif_init`). It must therefore be a valid C token shape — a
  # lowercase ASCII atom — not an Elixir module alias. Catch this at validate
  # time rather than at link time. See MOB_PLUGINS.md (nifs section).
  @nif_module_pattern ~r/^[a-z][a-z0-9_]*$/

  # Core/runtime NIF module names baked into the static driver table by
  # `MobDev.StaticNifs.default_nifs/0`. A plugin must not reuse one: the
  # driver-tab generator de-duplicates by `:module` keeping the *last* entry
  # (`StaticNifs.resolve/1`), so a plugin declaring e.g. `:crypto` silently
  # overrides the core builtin row — dropping its `builtin: true` flag and
  # repointing the `<module>_nif_init` symbol at the plugin's source. That
  # breaks the core NIF at runtime/link time, far from the manifest that
  # caused it. Catch the collision at validate time instead.
  @reserved_nif_modules MapSet.new(MobDev.StaticNifs.default_nifs(), & &1.module)

  defp add_nif_module_errors(result, manifest) when is_map(manifest) do
    errs =
      for n <- Map.get(manifest, :nifs, []),
          is_map(n),
          Map.has_key?(n, :module),
          err = nif_module_error(n[:module]),
          do: err

    %{result | errors: result.errors ++ errs}
  end

  defp add_nif_module_errors(result, _manifest), do: result

  defp nif_module_error(mod) when is_atom(mod) and not is_nil(mod) do
    cond do
      not Regex.match?(@nif_module_pattern, Atom.to_string(mod)) ->
        bad_nif_module_message(mod)

      MapSet.member?(@reserved_nif_modules, mod) ->
        reserved_nif_module_message(mod)

      true ->
        nil
    end
  end

  defp nif_module_error(other), do: bad_nif_module_message(other)

  defp reserved_nif_module_message(mod) do
    "nifs :module #{inspect(mod)} collides with a core/runtime NIF baked into " <>
      "the static driver table — it would silently override the core entry " <>
      "(dropping its builtin flag and repointing #{mod}_nif_init). Choose a " <>
      "plugin-specific name (e.g. :my_plugin_nif)"
  end

  defp bad_nif_module_message(value) do
    "nifs :module #{inspect(value)} must be a C-token atom matching " <>
      "/^[a-z][a-z0-9_]*$/ (e.g. :mob_bluetooth_nif), not an Elixir module — " <>
      "ERL_NIF_INIT uses it as the static-init symbol prefix"
  end

  # ui_components.ios.swift_struct names the SwiftUI struct the iOS bootstrap
  # codegen instantiates (`StructName(props: props)`, plus `send: send` with
  # `swift_init: :props_send`). It must therefore be a valid Swift identifier
  # — the codegen pastes it straight into source.
  # Catch a bad value at validate time rather than at swiftc time, where the
  # error is far from the manifest that produced it.
  @swift_identifier_pattern ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  defp add_swift_struct_errors(result, manifest) when is_map(manifest) do
    errs =
      for c <- Map.get(manifest, :ui_components, []),
          is_map(c),
          ios = c[:ios],
          is_map(ios),
          Map.has_key?(ios, :swift_struct),
          err = swift_struct_error(ios[:swift_struct]),
          do: err

    %{result | errors: result.errors ++ errs}
  end

  defp add_swift_struct_errors(result, _manifest), do: result

  defp swift_struct_error(value) when is_binary(value) do
    if Regex.match?(@swift_identifier_pattern, value),
      do: nil,
      else: bad_swift_struct_message(value)
  end

  defp swift_struct_error(other), do: bad_swift_struct_message(other)

  defp bad_swift_struct_message(value) do
    "ui_components.ios.swift_struct #{inspect(value)} must be a Swift " <>
      "identifier matching /^[A-Za-z_][A-Za-z0-9_]*$/ (e.g. \"MobSignaturePadView\") — " <>
      "the iOS bootstrap codegen instantiates it as `<StructName>(props: props)`"
  end

  # ui_components.ios.swift_init picks the initializer the iOS bootstrap calls:
  # `:props` (the default) or `:props_send`, which hands the view the
  # registry's send closure (MOB-585).
  @swift_inits [:props, :props_send]

  defp add_swift_init_errors(result, manifest) when is_map(manifest) do
    errs =
      for c <- Map.get(manifest, :ui_components, []),
          is_map(c),
          ios = c[:ios],
          is_map(ios),
          Map.has_key?(ios, :swift_init),
          err = swift_init_error(ios[:swift_init]),
          do: err

    %{result | errors: result.errors ++ errs}
  end

  defp add_swift_init_errors(result, _manifest), do: result

  @doc false
  # Shared with `MobDev.Plugin.IOSBootstrap.swift_source/1`, which stops the
  # build on a value it can't turn into an initializer call.
  @spec swift_init_error(term()) :: String.t() | nil
  def swift_init_error(value) when value in @swift_inits, do: nil

  def swift_init_error(value) do
    "ui_components.ios.swift_init #{inspect(value)} must be :props (the default: " <>
      "the iOS bootstrap calls `<StructName>(props: props)`) or :props_send " <>
      "(`<StructName>(props: props, send: send)`)"
  end

  # The manifest says which initializer the bootstrap calls; the plugin's Swift
  # says which one the struct has. When they disagree the host's Swift compile
  # fails, or (a `send` with a default) the view never gets the closure. Read
  # heuristically from the source, so a warning, not an error.
  defp add_swift_send_warnings(result, manifest, plugin_dir) when is_map(manifest) do
    sources =
      for rel <- declared_swift_files(manifest),
          {:ok, source} <- [File.read(Path.join(plugin_dir, rel))],
          do: source

    warns =
      for c <- Map.get(manifest, :ui_components, []),
          is_map(c),
          ios = c[:ios],
          is_map(ios),
          swift_struct = ios[:swift_struct],
          is_binary(swift_struct),
          swift_init = Map.get(ios, :swift_init, :props),
          warning =
            swift_send_warning(
              swift_struct,
              swift_init,
              swift_struct_takes_send(sources, swift_struct)
            ),
          do: warning

    %{result | warnings: result.warnings ++ warns}
  end

  defp add_swift_send_warnings(result, _manifest, _plugin_dir), do: result

  defp swift_send_warning(swift_struct, :props_send, false) do
    "ui_components.ios.swift_init is :props_send, but #{swift_struct} in ios.swift_files " <>
      "declares no `send` (a `let send: MobNativeSend` property or an init taking " <>
      "`send:`) — the host build would fail at `#{swift_struct}(props: props, send: send)`"
  end

  defp swift_send_warning(swift_struct, :props, true) do
    "#{swift_struct} declares `send`, but ui_components.ios.swift_init is not :props_send — " <>
      "the iOS bootstrap calls `#{swift_struct}(props: props)`, so the view never gets the " <>
      "send closure (or the host build fails). Add `swift_init: :props_send`"
  end

  defp swift_send_warning(_swift_struct, _swift_init, _takes_send), do: nil

  # A `send` stored property, or an init with a `send:` parameter, matched
  # against the type's direct members only (`direct_members/1`).
  @swift_send_member ~r/\b(?:let|var)\s+send\s*:|\binit\s*\([^)]*\bsend\s*:/

  @doc false
  # Whether `swift_struct`, as declared in `sources` (its `struct` body and any
  # `extension` of it), takes `send`. Only direct members count: a local
  # `let send` inside `body` or a nested type's `var send` does not.
  # `:not_found` when no source declares the struct: there is nothing to
  # compare. Line comments are ignored.
  @spec swift_struct_takes_send([String.t()], String.t()) :: boolean() | :not_found
  def swift_struct_takes_send(sources, swift_struct) do
    name = Regex.escape(swift_struct)
    sources = Enum.map(sources, &String.replace(&1, ~r{//[^\n]*}, ""))

    if Enum.any?(sources, &Regex.match?(~r/\bstruct\s+#{name}\b/, &1)) do
      sources
      |> Enum.flat_map(&type_bodies(&1, name))
      |> Enum.any?(&Regex.match?(@swift_send_member, direct_members(&1)))
    else
      :not_found
    end
  end

  defp type_bodies(source, name) do
    for [{start, len}] <-
          Regex.scan(~r/\b(?:struct|extension)\s+#{name}\b[^{]*\{/, source, return: :index) do
      offset = start + len
      balanced_body(binary_part(source, offset, byte_size(source) - offset))
    end
  end

  # The body with every nested `{…}` block removed, leaving the member
  # declarations (an init's parameter list stays; its body goes).
  defp direct_members(body) do
    {segments, _depth, from} =
      body
      |> :binary.matches(["{", "}"])
      |> Enum.reduce({[], 0, 0}, fn {pos, 1}, {acc, depth, from} ->
        case {:binary.at(body, pos), depth} do
          {?{, 0} -> {[binary_part(body, from, pos - from) | acc], 1, nil}
          {?{, d} -> {acc, d + 1, from}
          {?}, 1} -> {acc, 0, pos + 1}
          {?}, d} -> {acc, max(d - 1, 0), from}
        end
      end)

    tail = if from, do: [binary_part(body, from, byte_size(body) - from)], else: []
    segments |> Enum.reverse() |> Enum.concat(tail) |> Enum.join("\n")
  end

  # `rest` starts just inside an opening brace; returns up to its closing one.
  defp balanced_body(rest) do
    end_at =
      rest
      |> :binary.matches(["{", "}"])
      |> Enum.reduce_while(1, fn {pos, 1}, depth ->
        depth = if :binary.at(rest, pos) == ?{, do: depth + 1, else: depth - 1
        if depth == 0, do: {:halt, {:end, pos}}, else: {:cont, depth}
      end)

    case end_at do
      {:end, pos} -> binary_part(rest, 0, pos)
      _unclosed -> rest
    end
  end

  # ui_components.android.factory opts into generated registration and names
  # the Kotlin function pasted into MobPluginBootstrap. `composable` retains
  # its established role as the registry key.
  @kotlin_composable_pattern ~r/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/

  defp add_composable_errors(result, manifest) when is_map(manifest) do
    errs =
      for c <- Map.get(manifest, :ui_components, []),
          is_map(c),
          android = c[:android],
          is_map(android),
          Map.has_key?(android, :factory),
          err = android_factory_error(android[:factory]),
          do: err

    %{result | errors: result.errors ++ errs}
  end

  defp add_composable_errors(result, _manifest), do: result

  @doc false
  # Shared with `MobDev.Plugin.AndroidBootstrap.classify/1` so the native build
  # rejects an unpasteable factory name with the plugin named, not at Kotlin compile.
  @spec android_factory_error(term()) :: String.t() | nil
  def android_factory_error(value) when is_binary(value) do
    if Regex.match?(@kotlin_composable_pattern, value),
      do: nil,
      else: bad_composable_message(value)
  end

  def android_factory_error(other), do: bad_composable_message(other)

  defp bad_composable_message(value) do
    "ui_components.android.factory #{inspect(value)} must be a Kotlin " <>
      "identifier or dotted path matching /^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)*$/ " <>
      "(e.g. \"MobScene3dViewport\" or \"io.mob.scene3d.MobScene3dViewport\") — " <>
      "the Android bootstrap codegen invokes it as `<Factory>(props, send)`"
  end

  defp add_swift_import_errors(result, manifest, plugin_dir) do
    %{result | errors: result.errors ++ validate_swift_imports(manifest, plugin_dir)}
  end

  defp add_android_permission_errors(result, manifest, plugin_dir) do
    %{result | errors: result.errors ++ validate_android_permissions(manifest, plugin_dir)}
  end

  defp declared_ios_frameworks(manifest) do
    for fw <- List.wrap(get_in(manifest, [:ios, :frameworks])), is_binary(fw), do: fw
  end

  defp declared_swift_files(manifest) do
    for f <- List.wrap(get_in(manifest, [:ios, :swift_files])), is_binary(f), do: f
  end

  defp declared_android_permissions(manifest) do
    for p <- List.wrap(get_in(manifest, [:android, :permissions])), is_binary(p), do: p
  end

  # Matches `import Foundation`, `import SwiftUI`, `@testable import CoreLocation`
  # — Swift's basic module-import forms — and captures the module name. The
  # `[A-Z][A-Za-z0-9_]*` shape matches an iOS framework / Swift module name,
  # which always begins with an uppercase letter. Submodule imports like
  # `import struct Foundation.URL` capture `Foundation`, which is the
  # framework-level granularity the manifest tracks.
  @swift_import_pattern ~r/^[\t ]*(?:@testable[\t ]+)?import(?:[\t ]+(?:struct|class|enum|protocol|func|var|let|typealias))?[\t ]+([A-Z][A-Za-z0-9_]*)/m

  defp imported_frameworks(path) do
    case File.read(path) do
      {:ok, content} ->
        @swift_import_pattern
        |> Regex.scan(content, capture: :all_but_first)
        |> Enum.map(fn [m] -> m end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  # Matches `<uses-permission android:name="X"/>` (and its `</uses-permission>`
  # form) and captures the permission string. Tolerates whitespace and arbitrary
  # extra attributes on the element.
  @android_uses_permission_pattern ~r/<uses-permission\b[^>]*android:name\s*=\s*"([^"]+)"/

  # Scans `priv/native/android/**/*.xml` (plus a few historical paths) for
  # AndroidManifest fragments contributed by the plugin and returns a list of
  # `{rel_path, [permission_string]}` tuples — empty when the plugin ships no
  # such fragment.
  defp android_manifest_permissions(plugin_dir) do
    candidates =
      Path.wildcard(Path.join(plugin_dir, "priv/native/android/**/*.xml")) ++
        Path.wildcard(Path.join(plugin_dir, "priv/android/**/*.xml")) ++
        Path.wildcard(Path.join(plugin_dir, "android/**/AndroidManifest.xml"))

    for path <- Enum.uniq(candidates),
        File.regular?(path),
        perms = scan_android_permissions(path),
        perms != [] do
      {Path.relative_to(path, plugin_dir), perms}
    end
  end

  defp scan_android_permissions(path) do
    case File.read(path) do
      {:ok, content} ->
        @android_uses_permission_pattern
        |> Regex.scan(content, capture: :all_but_first)
        |> Enum.map(fn [p] -> p end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  defp add_warnings(result, manifest) do
    %{result | warnings: result.warnings ++ warnings(manifest)}
  end

  defp warnings(nil), do: []

  defp warnings(manifest) do
    single_platform_components(manifest) ++
      permission_review(manifest) ++
      plist_review(manifest) ++
      selftest_review(manifest)
  end

  # A warning in 0.7.17 so published plugins keep validating; an error in a
  # later release once the first-party plugins all carry one (MOB-418).
  defp selftest_review(manifest) do
    if Map.has_key?(manifest, :selftest) do
      []
    else
      [
        "missing selftest — declare `selftest: Module` (a Mob.Plugin.SelfTest) so " <>
          "`mix mob.selftest` and mob_ci can prove the plugin works on a device; " <>
          "a later mob_dev release makes this an error"
      ]
    end
  end

  defp single_platform_components(manifest) do
    for c <- Map.get(manifest, :ui_components, []),
        is_map(c),
        xor?(Map.has_key?(c, :ios), Map.has_key?(c, :android)) do
      "ui_components #{inspect(c[:atom] || c[:tag])} declares only one platform — " <>
        "the other platform will silently render nothing"
    end
  end

  defp permission_review(manifest) do
    case get_in(manifest, [:android, :permissions]) do
      [_ | _] = perms ->
        [
          "declares Android permissions #{inspect(perms)} — review before publishing (opt-in via activation)"
        ]

      _ ->
        []
    end
  end

  defp plist_review(manifest) do
    case get_in(manifest, [:ios, :plist_keys]) do
      m when is_map(m) and map_size(m) > 0 ->
        ["declares iOS plist_keys #{inspect(Map.keys(m))} — review before publishing"]

      _ ->
        []
    end
  end

  defp xor?(a, b), do: a != b

  # ── cross-plugin collision detection ──────────────────────────────────────

  # Counts DISTINCT plugins contributing each value (uniq per manifest first), so
  # a value a single plugin legitimately declares more than once — e.g. a
  # cross-platform NIF with one iOS + one Android entry sharing a `:module` — is
  # not mistaken for a cross-plugin collision. cross_validate is about CROSS-plugin
  # clashes; within-plugin duplicates are a single-plugin concern.
  defp collisions(owned, extractor, label) do
    owned
    |> Enum.flat_map(fn {owner, manifest} ->
      manifest |> extractor.() |> Enum.uniq() |> Enum.map(&{&1, owner})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    # The same plugin activated twice is one owner, not a clash.
    |> Enum.map(fn {value, owners} -> {value, Enum.uniq(owners)} end)
    |> Enum.filter(&match?({_value, [_, _ | _]}, &1))
    |> Enum.map(fn {value, owners} ->
      "#{length(owners)} activated plugins declare the same #{label}: #{inspect(value)} " <>
        "(#{Enum.join(owners, ", ")})"
    end)
  end

  defp component_atoms(manifest) do
    for c <- Map.get(manifest, :ui_components, []), is_map(c), c[:atom], do: c[:atom]
  end

  # Two plugins resolving to the same native view-registry key would silently
  # shadow each other (last-write-wins) at build time, so flag the collision.
  defp component_view_modules(manifest) do
    for c <- Map.get(manifest, :ui_components, []),
        is_map(c),
        ios = c[:ios],
        is_map(ios),
        is_binary(ios[:view_module]),
        do: ios[:view_module]
  end

  defp component_android_view_modules(manifest) do
    for c <- Map.get(manifest, :ui_components, []),
        is_map(c),
        android = c[:android],
        is_map(android),
        key = android_registry_key(c, android),
        is_binary(key),
        do: key
  end

  defp android_registry_key(component, android) do
    cond do
      is_binary(android[:composable]) -> android[:composable]
      is_binary(android[:view_module]) -> android[:view_module]
      Map.has_key?(android, :factory) -> get_in(component, [:ios, :view_module])
      true -> nil
    end
  end

  defp screen_routes(manifest) do
    for s <- Map.get(manifest, :screens, []), is_map(s), s[:default_route], do: s[:default_route]
  end

  defp repo_namespaces(manifest) do
    case get_in(manifest, [:migrations, :repo_namespace]) do
      nil -> []
      ns -> [ns]
    end
  end

  # Two plugins declaring the same NIF :module both compile a `<module>.c/.zig`
  # with `STATIC_ERLANG_NIF_LIBNAME=<module>`, producing a duplicate
  # `<module>_nif_init` symbol → link/build failure. (Distinct from the
  # plugin-vs-core check in validate_plugin/3, which guards reserved names.)
  defp nif_modules(manifest) do
    for n <- Map.get(manifest, :nifs, []), is_map(n), is_atom(n[:module]), do: n[:module]
  end

  # cpp_archive NIFs static-link a libNAME.a into the app; two plugins emitting
  # the same NIF-init symbol would be a duplicate-symbol link failure that the
  # nifs.module guard doesn't catch (distinct modules can declare the same
  # :nm_symbol). Collect the declared symbols so cross-validation flags a clash.
  defp archive_nm_symbols(manifest) do
    for n <- Map.get(manifest, :nifs, []),
        is_map(n),
        n[:lang] == :cpp_archive,
        is_binary(n[:nm_symbol]),
        do: n[:nm_symbol]
  end

  # Plugin Swift sources are compiled into the one iOS app target; two plugins
  # shipping a file with the same basename collide in the build.
  defp swift_basenames(manifest) do
    for p <- get_in(manifest, [:ios, :swift_files]) || [], is_binary(p), do: Path.basename(p)
  end

  # Same for the single Android JNI-thunk C source.
  defp jni_basenames(manifest) do
    case get_in(manifest, [:android, :jni_source]) do
      p when is_binary(p) -> [Path.basename(p)]
      _ -> []
    end
  end

  # Two plugins registering the same fully-qualified bridge class would have
  # MobPluginBootstrap.registerAll call `<class>.register()` twice (and their
  # bridge_kt land at the same package-path destination — last writer wins).
  defp bridge_class_names(manifest) do
    case get_in(manifest, [:android, :bridge_class]) do
      c when is_binary(c) -> [c]
      _ -> []
    end
  end

  # Two plugins contributing a manifest component with the same android:name
  # would duplicate it in the app's <application> (the merge is idempotent per
  # name, so the second plugin's would be dropped — a silent loss). Key the
  # collision on the component name. Reuses the Merge gatherer for the snippet
  # set so the two can't drift.
  defp manifest_component_names(manifest) do
    Merge.android_manifest_snippets([{".", manifest}])
    |> Enum.flat_map(fn %{snippet: s} -> component_name(s) end)
  end

  defp component_name(snippet) do
    case Regex.run(~r/android:name="([^"]+)"/, snippet) do
      [_, name] -> [name]
      _ -> []
    end
  end

  # Two plugins copying a res file to the same destination (e.g. both ship
  # res/xml/apduservice.xml) would clobber each other. Key on the derived dest;
  # reuses the Merge gatherer so the dest derivation stays single-sourced.
  defp res_file_dests(manifest) do
    Merge.android_res_files([{".", manifest}]) |> Enum.map(& &1.dest)
  end

  # Two plugins setting the same Info.plist key: Merge.plist_keys/1 keeps the
  # later value, silently dropping the earlier one. Keyed by string name, as
  # Merge keys them, so `:K` in one manifest and `"K"` in another still clash.
  # Usage descriptions every plugin declares as strings combine instead and are
  # exempted in cross_validate/2.
  defp plist_key_names(manifest) do
    case get_in(manifest, [:ios, :plist_keys]) do
      m when is_map(m) -> Enum.map(Map.keys(m), &to_string/1)
      _ -> []
    end
  end

  # Two plugins supervising a worker with the same registered name collide at
  # boot (`{:already_started, _}`); the second child fails to start. A child is
  # a module, `{module, arg}`, or a child-spec map — key the collision on its id.
  defp supervised_workers(manifest) do
    for child <- get_in(manifest, [:lifecycle, :supervised]) || [], do: worker_id(child)
  end

  defp worker_id(mod) when is_atom(mod), do: mod
  defp worker_id({mod, _arg}) when is_atom(mod), do: mod
  defp worker_id(%{id: id}), do: id
  defp worker_id(other), do: other

  # Two plugins with the identical notification `:match` create ambiguous
  # routing — dispatch walks handlers in order and the first-registered wins, so
  # the other plugin silently never fires. (Equality catches the obvious clash;
  # semantic overlap of predicate matches is undecidable and out of scope.)
  defp notification_matches(manifest) do
    for h <- get_in(manifest, [:notifications, :handlers]) || [],
        is_map(h),
        Map.has_key?(h, :match),
        do: h.match
  end

  # Only one plugin's default_font can actually apply (Mob.Theme.fonts[:default]
  # is a single value) — so unlike the other collision checks above, the
  # conflict isn't "two plugins picked the same value", it's "two plugins
  # picked ANY value at all". A constant sentinel makes collisions/3's
  # same-value-from-2+-plugins logic detect exactly that: every declaring
  # plugin contributes the identical sentinel, so 2+ declarations always
  # collide regardless of what path each one names.
  defp default_font_declared(manifest) do
    case Map.get(manifest, :default_font) do
      %{family: family, file: file} when is_binary(family) and is_binary(file) -> [:default_font]
      _ -> []
    end
  end
end
