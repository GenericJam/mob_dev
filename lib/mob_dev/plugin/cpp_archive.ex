defmodule MobDev.Plugin.CppArchive do
  @moduledoc """
  Cross-compiles a plugin's `lang: :cpp_archive` NIF — a set of C/C++ sources —
  into `lib<module>.a` for one target ABI, and verifies the NIF-init symbol is
  present. The archive is then static-linked into the app's single signed native
  binary (same slot as `crypto.a` / `libnx_eigen.a`).

  This is the generic, manifest-driven generalization of `MobDev.NxEigenNif`:
  the sources, include dirs, CXXFLAGS, and expected symbol all come from the
  plugin's `Merge.static_archives/2` spec rather than being hardcoded. It exists
  because the single-source `:c`/`:zig` plugin NIF path (compiled inline by
  `build.zig`) can't express a C++ build with external headers (Eigen/Fine),
  RTTI/exceptions, a per-arch hardening flag set, and an archive output.

  ## Why static-link (same as every on-device NIF)

    * **Android.** A separately-`dlopen`'d `.so` inherits `RTLD_LOCAL`, hiding
      the BEAM's `enif_*` symbols → `on_load` fails. Static-linking lets the
      BEAM resolve the init symbol via `dlsym(RTLD_DEFAULT)` on the app binary.
    * **iOS.** The App Store forbids loading unsigned dylibs / `dlopen`; the NIF
      must already be in the signed binary.

  ## What the builder forces vs. what the plugin controls

  The builder forces only `-fPIC` (a static lib linked into a shared object must
  be position-independent) and the compile/output flags (`-c -o`). Everything
  else — C++ standard, optimization, visibility, exceptions, the
  `-DSTATIC_ERLANG_NIF_LIBNAME=…` that fixes the emitted init symbol, and any
  Android hardening — is the plugin's via `:cxxflags` / `:cxxflags_android` /
  `:cxxflags_ios` (and `:cflags*` for `.c` sources), so a plugin author keeps
  control of its own ABI. One exception: Arm-only flags (`-mbranch-protection=`)
  in the Android lists are dropped on `:android_x86_64`, where clang rejects
  them, so one Android flag list can serve every ABI.

  ## C and Objective-C sources

  A `.c` or `.m` entry in `:sources` is compiled by the target's C driver
  (`clang`, not `clang++`) with `:cflags` / `:cflags_android` / `:cflags_ios` in
  place of the CXXFLAGS (forced `-fPIC`, the target ABI flags and the `-I`
  includes still apply). Mixed C/C++ libraries such as ggml need this: their
  `.c` files are not valid C++. An Objective-C NIF (`.m`) archived beside an
  Objective-C++ renderer (`.mm`) needs it too: clang++ compiles a `.m` as
  Objective-C, and a C++ flag such as `-std=gnu++17` is then a hard error.
  Every other extension goes to `clang++`, which picks the language from the
  extension (`.cpp`/`.cc` C++, `.mm` Objective-C++).

  Object files are named `<basename>-<hash of the source path>.o`, so two sources
  with the same basename in different directories (ggml's `quants.c` and
  `arch/arm/quants.c`) both land in the archive. Sources compile in parallel.

  ## Symbol isolation (`isolate_symbols: true`)

  Every archive lands in one native binary, so two NIFs that define the same
  global (generated glue such as unifex's, a vendored helper) collide at link
  time, or one silently binds to the other's copy. An entry that sets
  `isolate_symbols: true` is prelinked after compiling: its objects become one
  relocatable object whose only global defined symbol is `:nm_symbol`, and
  `lib<module>.a` holds just that object. References the NIF makes (`enif_*`,
  libc, a `:prebuilt` bundle's archives) stay undefined and link as before;
  bundle archives are not folded in.

    * **iOS.** `ld -r -arch arm64 -platform_version <ios|ios-simulator> 17.0
      17.0 -exported_symbol _<nm_symbol>`, plus `-exported_symbol` for
      `_OBJC_CLASS_$_*` and `_OBJC_METACLASS_$_*`: the ObjC runtime has one
      class namespace, so a class name two NIFs share must stay a link error
      rather than become a silent runtime pick of one NIF's class.
    * **Android.** `ld.lld -r`, then `llvm-objcopy --keep-global-symbol=<nm_symbol>`.

  The prelinked object's `nm` listing is then checked, and the build fails if
  `:nm_symbol` isn't a global function, if any other symbol (ObjC classes
  aside) is still a global definition, or if any common symbol remains. A
  NIF compiled with `-fvisibility=hidden` must mark its init
  `__attribute__((visibility("default")))`, or the prelink makes it local. A
  tentative C definition (`int x;` compiled with `-fcommon`, which Apple clang
  does by default for C) is a common symbol: Apple's `ld -r` leaves it global,
  and `llvm-objcopy` turns it into a local common that the final link gives no
  storage. Compile with `-fno-common` (in `:cflags`) or rename the symbol per
  NIF.
  """

  alias MobDev.NdkVersion
  alias MobDev.Release.{Errors, Shell}

  @android_api 28
  @ios_min_version "17.0"

  @forced_cxxflags ["-fPIC"]

  @doc "All target ABIs a cpp_archive can be built for."
  @spec targets() :: [atom()]
  def targets, do: [:android_arm64, :android_arm32, :android_x86_64, :ios_sim, :ios_device]

  # ── Pure surface (unit-tested) ───────────────────────────────────────────

  # Target-intrinsic ABI flags the builder always supplies (like -fPIC): the
  # armeabi-v7a Android ABI mandates these for correct code-gen, so they belong
  # to the target, not the plugin — a plugin author shouldn't have to know them.
  defp target_abi_cxxflags(:android_arm32),
    do: ["-march=armv7-a", "-mfloat-abi=softfp", "-mthumb"]

  defp target_abi_cxxflags(_), do: []

  # `:cxxflags_android` / `:cflags_android` serve every Android ABI, but some
  # Android hardening flags exist only for Arm: clang rejects
  # `-mbranch-protection=` (PAC/BTI) for x86_64 outright. Dropping them on the
  # x86_64 target lets one flag list keep its arm64 hardening and still build
  # for the emulator.
  @arm_only_flag_prefixes ["-mbranch-protection="]

  defp drop_foreign_flags(flags, :android_x86_64),
    do: Enum.reject(flags, &String.starts_with?(&1, @arm_only_flag_prefixes))

  defp drop_foreign_flags(flags, _target_id), do: flags

  @doc """
  Assemble the full CXXFLAGS for one target: forced `-fPIC` + the target's
  intrinsic ABI flags (e.g. armv7 flags for android_arm32), then the plugin's
  base `:cxxflags`, then the target's platform-specific flags
  (`:cxxflags_android` / `:cxxflags_ios`), then `-I` for each resolved include
  dir (order preserved). Arm-only flags (`-mbranch-protection=`) are dropped on
  `:android_x86_64`. Pure — silent flag drops are the regression class this
  whole module guards against, so it's directly testable.
  """
  @spec cxxflags(map(), atom(), [Path.t()]) :: [String.t()]
  def cxxflags(spec, target_id, includes) when is_map(spec) and is_list(includes),
    do: assemble_flags(spec, target_id, includes, :cxxflags, :cxxflags_android, :cxxflags_ios)

  @doc """
  Assemble the full CFLAGS for one target's `.c` / `.m` sources: the same shape as
  `cxxflags/3` (forced `-fPIC`, target ABI flags, plugin flags, `-I` includes in
  order) but reading `:cflags` and `:cflags_android` / `:cflags_ios`, so no C++
  flag (`-std=c++17`, `-fno-rtti`, …) reaches the C compiler. Pure.
  """
  @spec cflags(map(), atom(), [Path.t()]) :: [String.t()]
  def cflags(spec, target_id, includes) when is_map(spec) and is_list(includes),
    do: assemble_flags(spec, target_id, includes, :cflags, :cflags_android, :cflags_ios)

  defp assemble_flags(spec, target_id, includes, base_key, android_key, ios_key) do
    platform_flags =
      case platform_of(target_id) do
        :android -> List.wrap(spec[android_key])
        :ios -> List.wrap(spec[ios_key])
      end

    plugin_flags = drop_foreign_flags(List.wrap(spec[base_key]) ++ platform_flags, target_id)

    @forced_cxxflags ++
      target_abi_cxxflags(target_id) ++
      plugin_flags ++
      Enum.map(includes, &"-I#{&1}")
  end

  @doc """
  Object-file name for a source: `<basename>-<8 hex of the source path's
  SHA-256>.o`. Stable across builds, and distinct for same-named sources in
  different directories (a plain `<basename>.o` let the second overwrite the
  first, silently dropping its symbols from the archive). Pure.
  """
  @spec object_name(Path.t()) :: String.t()
  def object_name(source) when is_binary(source) do
    hash =
      :crypto.hash(:sha256, source) |> Base.encode16(case: :lower) |> binary_part(0, 8)

    Path.basename(source, Path.extname(source)) <> "-" <> hash <> ".o"
  end

  @doc "Whether a source compiles through the C driver (`.c`, `.m`) rather than `clang++`. Pure."
  @spec c_source?(Path.t()) :: boolean()
  def c_source?(source) when is_binary(source), do: Path.extname(source) in [".c", ".m"]

  @doc """
  Resolve a spec's `:sources`/`:includes` (a mix of absolute strings and
  `{:dep, name, subpath}` tokens left by `Merge.static_archives/2`) to absolute
  paths, resolving dep tokens against `deps_path`. Pure.
  """
  @spec resolve_deps([Path.t() | {:dep, atom(), String.t()}], Path.t()) :: [Path.t()]
  def resolve_deps(entries, deps_path) when is_list(entries) do
    for entry <- entries do
      case entry do
        {:dep, name, sub} -> Path.join([deps_path, Atom.to_string(name), sub])
        bin when is_binary(bin) -> bin
      end
    end
  end

  @doc "Archive filename for a NIF module — `lib<module>.a`."
  @spec archive_name(atom()) :: String.t()
  def archive_name(module) when is_atom(module), do: "lib#{module}.a"

  @doc """
  Parse `nm` output and confirm the expected init symbol is exported (`T`).
  Mirrors `MobDev.NxEigenNif.check_symbol_present/3`. Pure.
  """
  @spec check_symbol_present(binary(), String.t(), Path.t()) :: :ok | Errors.t()
  def check_symbol_present(nm_output, expected_symbol, archive) when is_binary(nm_output) do
    pattern = ~r/^\s*[0-9a-f]+ T #{Regex.escape(expected_symbol)}\s*$/m

    if Regex.match?(pattern, nm_output) do
      :ok
    else
      Errors.precondition(
        "expected `T #{expected_symbol}` not found in #{archive} — the " <>
          "cpp_archive plugin's sources didn't emit it. Check the source's " <>
          "ERL_NIF_INIT / -DSTATIC_ERLANG_NIF_LIBNAME and :nm_symbol agree."
      )
    end
  end

  # Objective-C classes stay global on iOS. The ObjC runtime has one class
  # namespace whatever the linker sees, so hiding `_OBJC_CLASS_$_X` would let
  # two NIFs that define the same class link, and one would then run the other's
  # class. Kept global, a duplicate class fails the link instead.
  @objc_class_prefixes ["_OBJC_CLASS_$_", "_OBJC_METACLASS_$_"]

  @doc """
  The commands that prelink a NIF's `objects` into the single relocatable
  object `out`, leaving only `nm_symbol` (the ELF name, no Mach-O underscore)
  global, plus, on iOS, any Objective-C class it defines. One command on iOS
  (`ld -r … -exported_symbol`), two on Android (`ld.lld -r`, then
  `llvm-objcopy --keep-global-symbol`). `opts` takes `:ndk_root` as `build/3`
  does. Pure.
  """
  @spec prelink_commands(atom(), String.t(), [Path.t()], Path.t(), keyword()) :: [[String.t()]]
  def prelink_commands(target_id, nm_symbol, objects, out, opts \\ [])
      when is_binary(nm_symbol) and is_list(objects) and is_binary(out) do
    tools = tools(target_id, opts)

    case platform_of(target_id) do
      :ios ->
        exports =
          Enum.map(@objc_class_prefixes, &(&1 <> "*")) ++ [nm_symbol(target_id, nm_symbol)]

        [
          tools.ld ++
            ["-r", "-arch", "arm64"] ++
            ["-platform_version", ld_platform(target_id), @ios_min_version, @ios_min_version] ++
            Enum.flat_map(exports, &["-exported_symbol", &1]) ++
            ["-o", out | objects]
        ]

      :android ->
        [
          tools.ld ++ ["-r", "-o", out | objects],
          tools.objcopy ++ ["--keep-global-symbol=" <> nm_symbol, out]
        ]
    end
  end

  @doc """
  Parse the `nm` listing of a prelinked object and confirm `expected_symbol`
  (as `nm` prints it: underscored on Mach-O) is defined as a global function
  (`T`), is the only global definition besides Objective-C classes, and that no
  common symbol remains. Undefined references (`U`) and local symbols are fine;
  anything else fails the build with the leftovers named. Pure.
  """
  @spec check_isolated(binary(), String.t(), Path.t()) :: :ok | Errors.t()
  def check_isolated(nm_output, expected_symbol, object) when is_binary(nm_output) do
    entries = for line <- String.split(nm_output, "\n"), e <- List.wrap(nm_entry(line)), do: e

    leftovers =
      for {type, name} <- entries,
          name != expected_symbol,
          leftover_type?(type),
          not String.starts_with?(name, @objc_class_prefixes),
          do: "#{type} #{name}"

    cond do
      leftovers != [] ->
        Errors.precondition(
          "isolate_symbols: #{object} still has #{length(leftovers)} symbol(s) besides " <>
            "`#{expected_symbol}` that are global or common: #{Enum.join(leftovers, ", ")}. " <>
            "A `C` (common) symbol is a tentative C definition such as `int x;`: " <>
            "compile with -fno-common (add it to :cflags) or rename the symbol per NIF."
        )

      {"T", expected_symbol} not in entries ->
        Errors.precondition(
          "isolate_symbols: #{object} has no global `T #{expected_symbol}` after the " <>
            "prelink. Compiled with -fvisibility=hidden, the NIF init is hidden and " <>
            "the prelink makes it local: mark it __attribute__((visibility(\"default\"))). " <>
            "Otherwise check ERL_NIF_INIT / -DSTATIC_ERLANG_NIF_LIBNAME and :nm_symbol agree."
        )

      true ->
        :ok
    end
  end

  # `nm` / `llvm-nm` lines are `<addr> <type> <name>`, or `<type> <name>` for an
  # undefined symbol (blank address). A name may contain spaces (ObjC methods
  # such as `-[Foo bar]`, Mach-O `(indirect for _x)`).
  defp nm_entry(line) do
    case Regex.run(~r/^\s*(?:[0-9a-fA-F]+\s+)?([A-Za-z?-])\s+(\S.*?)\s*$/, line,
           capture: :all_but_first
         ) do
      [type, name] -> {type, name}
      nil -> nil
    end
  end

  # An uppercase type is a global (`U`, undefined, is fine). A common symbol is
  # a leftover whatever its binding: a local common gets no storage in the
  # final link.
  defp leftover_type?("U"), do: false
  defp leftover_type?(type) when type in ["C", "c"], do: true
  defp leftover_type?(type), do: String.match?(type, ~r/^[A-Z]$/)

  # ── Build entrypoint ──────────────────────────────────────────────────────

  @doc """
  Compile + archive + verify a cpp_archive `spec` (from `Merge.static_archives/2`)
  for one `target_id`. Returns `{:ok, %{module:, archive:, objects:}}` or a
  tagged error.

  Options:
    * `:out_dir` — where the archive + per-arch objs land. **Required.**
    * `:erts_include` — per-target `erts-VSN/include/` dir (carries `erl_nif.h`).
      **Required.**
    * `:deps_path` — for resolving `{:dep, …}` include tokens (defaults to
      `Mix.Project.deps_path/0`).
    * `:ndk_root` — Android NDK root (Android targets; default derived).

  A spec with `isolate_symbols: true` is prelinked into one object before
  archiving (see "Symbol isolation" above).
  """
  @spec build(map(), atom(), keyword()) :: {:ok, map()} | Errors.t()
  def build(spec, target_id, opts \\ [])
      when is_map(spec) and
             target_id in [:android_arm64, :android_arm32, :android_x86_64, :ios_sim, :ios_device] do
    shell = Shell.impl()

    with {:ok, out_dir} <- require_opt(opts, :out_dir),
         {:ok, erts_inc} <- require_opt(opts, :erts_include),
         {:ok, _} <- require_field(spec, :nm_symbol),
         {:ok, _} <- require_sources(spec),
         {:ok, isolate?} <- isolate_flag(spec) do
      deps_path = opts[:deps_path] || Mix.Project.deps_path()

      includes =
        resolve_deps(spec.includes, deps_path) ++ [erts_inc, Path.join(erts_inc, "internal")]

      sources = resolve_deps(spec.sources, deps_path)
      arch_dir = arch_dir(target_id)
      obj_dir = Path.join([out_dir, "obj", arch_dir])
      archive = Path.join(out_dir, archive_name(spec.module))

      flags = %{
        cxx: cxxflags(spec, target_id, includes),
        cc: cflags(spec, target_id, includes)
      }

      tools = tools(target_id, opts)

      with :ok <- precheck(sources, target_id, shell, opts),
           :ok <- shell.mkdir_p(obj_dir),
           :ok <- shell.mkdir_p(out_dir),
           {:ok, objects} <- compile_sources(shell, tools, flags, sources, obj_dir),
           {:ok, members} <- archive_members(isolate?, spec, target_id, objects, obj_dir, opts),
           :ok <- shell.rm_f(archive),
           {:ok, _} <- shell.cmd(tools.ar ++ ["rcs", archive | members], []),
           {:ok, _} <- shell.cmd(tools.ranlib ++ [archive], []),
           {:ok, nm_out} <- shell.cmd(tools.nm ++ [archive], []),
           :ok <- check_symbol_present(nm_out, nm_symbol(target_id, spec.nm_symbol), archive) do
        {:ok, %{module: spec.module, archive: archive, objects: objects}}
      end
    end
  end

  # Without isolation the compiled objects are the archive's members; with it,
  # the one prelinked object is, once its symbol table checks out.
  defp archive_members(false, _spec, _target_id, objects, _obj_dir, _opts), do: {:ok, objects}

  defp archive_members(true, spec, target_id, objects, obj_dir, opts) do
    shell = Shell.impl()
    out = Path.join(obj_dir, "#{spec.module}.prelinked.o")
    commands = prelink_commands(target_id, spec.nm_symbol, objects, out, opts)

    with {:ok, _} <- run_all(shell, commands),
         {:ok, nm_out} <- shell.cmd(tools(target_id, opts).nm ++ [out], []),
         :ok <- check_isolated(nm_out, nm_symbol(target_id, spec.nm_symbol), out) do
      {:ok, [out]}
    end
  end

  defp run_all(shell, commands) do
    Enum.reduce_while(commands, {:ok, ""}, fn argv, _acc ->
      case shell.cmd(argv, []) do
        {:ok, _} = ok -> {:cont, ok}
        err -> {:halt, err}
      end
    end)
  end

  # Mach-O nm prefixes symbols with an underscore; ELF (Android) doesn't.
  defp nm_symbol(target_id, sym) do
    case platform_of(target_id) do
      :ios -> "_" <> sym
      :android -> sym
    end
  end

  # Compiles every source (in parallel, results kept in source order) and
  # returns the object paths, or the first failure. `.c` goes to the C driver
  # with CFLAGS, everything else to clang++ with CXXFLAGS.
  defp compile_sources(shell, tools, flags, sources, obj_dir) do
    sources
    |> Task.async_stream(
      fn src ->
        obj = Path.join(obj_dir, object_name(src))

        {driver, driver_flags} =
          if c_source?(src), do: {tools.cc, flags.cc}, else: {tools.cxx, flags.cxx}

        case shell.cmd(driver ++ driver_flags ++ ["-c", "-o", obj, src], []) do
          {:ok, _} -> {:ok, obj}
          err -> err
        end
      end,
      ordered: true,
      timeout: :infinity,
      max_concurrency: System.schedulers_online()
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, obj}}, {:ok, acc} -> {:cont, {:ok, [obj | acc]}}
      {:ok, err}, _acc -> {:halt, err}
    end)
    |> case do
      {:ok, objs} -> {:ok, Enum.reverse(objs)}
      err -> err
    end
  end

  defp precheck(sources, target_id, shell, opts) do
    missing = Enum.reject(sources, &shell.file?/1)

    cond do
      missing != [] ->
        Errors.precondition("cpp_archive sources missing: #{Enum.join(missing, ", ")}")

      platform_of(target_id) == :android ->
        android_precheck(opts)

      true ->
        :ok
    end
  end

  defp android_precheck(opts) do
    ndk_root = opts[:ndk_root] || default_ndk_root()
    version = NdkVersion.effective()

    cond do
      not NdkVersion.installed?(version) ->
        Errors.precondition(
          "Android NDK #{version} not installed — #{NdkVersion.install_command()}"
        )

      not File.dir?(Path.join([ndk_root, "toolchains/llvm/prebuilt"])) ->
        Errors.precondition("NDK toolchain not found at #{ndk_root}")

      true ->
        :ok
    end
  end

  defp require_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, v} when is_binary(v) and v != "" -> {:ok, v}
      _ -> Errors.precondition("MobDev.Plugin.CppArchive.build/3 requires #{inspect(key)}")
    end
  end

  defp require_field(spec, key) do
    case Map.get(spec, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> Errors.precondition("cpp_archive spec requires #{inspect(key)}")
    end
  end

  defp require_sources(%{sources: [_ | _] = s}), do: {:ok, s}
  defp require_sources(_), do: Errors.precondition("cpp_archive spec requires non-empty :sources")

  # Also checked by Manifest validation, but a host build doesn't run that, and
  # a non-boolean must not quietly skip isolation.
  defp isolate_flag(spec) do
    case Map.get(spec, :isolate_symbols, false) do
      flag when is_boolean(flag) ->
        {:ok, flag}

      other ->
        Errors.precondition(
          "cpp_archive spec :isolate_symbols must be true or false, got: #{inspect(other)}"
        )
    end
  end

  # ── Target plumbing (same toolchain layout as MobDev.NxEigenNif) ───────────

  defp platform_of(:android_arm64), do: :android
  defp platform_of(:android_arm32), do: :android
  defp platform_of(:android_x86_64), do: :android
  defp platform_of(:ios_sim), do: :ios
  defp platform_of(:ios_device), do: :ios

  defp arch_dir(:android_arm64), do: "aarch64-unknown-linux-android"
  defp arch_dir(:android_arm32), do: "arm-unknown-linux-androideabi"
  defp arch_dir(:android_x86_64), do: "x86_64-unknown-linux-android"
  defp arch_dir(:ios_sim), do: "aarch64-apple-iossimulator"
  defp arch_dir(:ios_device), do: "aarch64-apple-ios"

  defp tools(target_id, opts)
       when target_id in [:android_arm64, :android_arm32, :android_x86_64] do
    bin = android_toolchain_bin(opts)

    %{
      cxx: [Path.join(bin, android_cxx_name(target_id))],
      cc: [Path.join(bin, String.trim_trailing(android_cxx_name(target_id), "++"))],
      ar: [Path.join(bin, "llvm-ar")],
      ranlib: [Path.join(bin, "llvm-ranlib")],
      nm: [Path.join(bin, "llvm-nm")],
      ld: [Path.join(bin, "ld.lld")],
      objcopy: [Path.join(bin, "llvm-objcopy")]
    }
  end

  defp tools(target_id, _opts) when target_id in [:ios_sim, :ios_device] do
    sdk = ios_sdk_name(target_id)
    target = ["-arch", "arm64", ios_min_flag(target_id)]

    %{
      cxx: ["xcrun", "-sdk", sdk, "clang++"] ++ target ++ ["-stdlib=libc++"],
      cc: ["xcrun", "-sdk", sdk, "clang"] ++ target,
      ar: ["xcrun", "-sdk", sdk, "ar"],
      ranlib: ["xcrun", "-sdk", sdk, "ranlib"],
      nm: ["xcrun", "-sdk", sdk, "nm"],
      ld: ["xcrun", "-sdk", sdk, "ld"]
    }
  end

  defp android_cxx_name(:android_arm64), do: "aarch64-linux-android#{@android_api}-clang++"
  defp android_cxx_name(:android_arm32), do: "armv7a-linux-androideabi#{@android_api}-clang++"
  defp android_cxx_name(:android_x86_64), do: "x86_64-linux-android#{@android_api}-clang++"

  defp ios_sdk_name(:ios_sim), do: "iphonesimulator"
  defp ios_sdk_name(:ios_device), do: "iphoneos"

  # Apple ld's `-platform_version` platform name for each iOS target.
  defp ld_platform(:ios_sim), do: "ios-simulator"
  defp ld_platform(:ios_device), do: "ios"

  @doc "The deployment-target flag an iOS archive is compiled for. Pure."
  @spec ios_min_flag(:ios_sim | :ios_device) :: String.t()
  def ios_min_flag(:ios_sim), do: "-mios-simulator-version-min=#{@ios_min_version}"
  def ios_min_flag(:ios_device), do: "-miphoneos-version-min=#{@ios_min_version}"

  # Honors ANDROID_HOME / ANDROID_SDK_ROOT via the shared NdkVersion helper —
  # do NOT re-derive the SDK path here (MOB-89: this used to hardcode
  # ~/Library/Android/sdk, breaking builds where the NDK lives elsewhere).
  defp default_ndk_root, do: NdkVersion.root()

  defp android_toolchain_bin(opts) do
    case opts[:ndk_root] do
      nil -> NdkVersion.toolchain_bin()
      root -> Path.join([root, "toolchains", "llvm", "prebuilt", NdkVersion.host(), "bin"])
    end
  end
end
