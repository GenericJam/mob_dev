defmodule MobDev.OtpAssetBundle do
  @moduledoc """
  Builds the `assets/otp.zip` that release-mode Android Mob apps extract on
  first launch.

  Mirrors the elixir-desktop example-app pattern (their `Bridge.kt:unpackZip()`)
  but with Mob-specific stripping inherited from the iOS release pass — drops
  unused OTP libs and standalone executables to shave bundle size and avoid
  shipping anything Mob never actually executes.

  Called from `mix mob.release --android` (Workstream 3). Kept as a separate
  module so the strip rules + zip layout are testable without spinning up
  the full release pipeline.

  ## Layout produced

      otp.zip
      ├── erts-VSN/...           (BEAM emulator support — minus bin/)
      ├── lib/elixir-VSN/...
      ├── lib/logger-VSN/...
      ├── lib/eex-VSN/...
      ├── lib/<other-otp-libs-the-app-uses>/...
      └── releases/...

  The `MobBridge.extractOtpIfNeeded()` Kotlin function unzips this into
  `<filesDir>/otp/` on first launch, keyed by `PackageInfo.lastUpdateTime`
  so app updates trigger a re-extract.

  ## What gets stripped

  Three categories, mirroring the iOS strip pass in `MobDev.Release`:

  1. **Whole OTP libs the framework doesn't use** — `megaco`, `runtime_tools`,
     `wx`, `observer`, `debugger`, etc. These are dead weight in a Mob app.
     A lib in that list is kept when the app needs it: anything in the
     `:required_apps` closure (`MobDev.OtpRequiredApps`). Stripping a lib a
     shipped app lists in its `.app` makes starting that app fail on the
     device, e.g. `{:inets, {~c"no such file or directory", ~c"inets.app"}}`.
  2. **Standalone executables** — `priv/bin/*` and `erts-*/bin/*`. The few
     that Mob actually executes (`erl_child_setup`, `inet_gethost`, `epmd`)
     are packaged separately in `jniLibs/<abi>/` as `lib<name>.so` so they
     get the `apk_data_file` SELinux label that allows execve from
     untrusted_app. The rest aren't reachable.
  3. **Static archives (`.a`)** — already linked into the app's native lib
     at build time. Shipping them inside the runtime tree is pure waste.
  4. **Build-time files** — `lib/*/{src,include,doc}`,
     `erts-*/{doc,man,src,include}` and `usr/include`: sources, headers and
     documentation, read by no running BEAM.
  5. **macOS AppleDouble files** (`._*`), which mob's OTP tarballs carry next
     to almost every file. Removed first: a `._*.beam` is not a BEAM.
  6. **Optional BEAM chunks** — every `.beam` of the tree, the app's flat
     directory included, is rebuilt with OTP 29's significant chunks plus `Attr`
     (the device's runtime). `Dbgi`, `Docs`, `ExCk`, `CInf`... go; `Attr`
     stays (`Module.__info__(:attributes)`, behaviours). A BEAM that cannot
     be stripped fails the build.

  `.so` files inside OTP libs (e.g. `priv/lib/asn1.so`) are KEPT in the zip —
  they're loaded by the BEAM at runtime via `dlopen()`, which works fine from
  app data dir on Android (only `execve()` is blocked).
  """

  @stripped_lib_prefixes ~w(
    megaco runtime_tools erl_interface os_mon wx et eunit
    observer debugger diameter edoc tools snmp dialyzer
    syntax_tools parsetools xmerl reltool inets ftp tftp
  )

  @doc """
  Builds the OTP asset zip from `source_otp_tree` into `target_zip_path`.

  Returns `{:ok, %{zipped_files: count, original_size_kb: integer,
  zip_size_kb: integer, kept_required: [String.t()]}}` on success,
  `{:error, reason}` on failure. `kept_required` lists the libs of the strip
  set kept because the app needs them.

  ## Options

    * `:required_apps` — names of the apps the release starts (normally
      `MobDev.HotPush.runtime_lib_names(target: :android_release)`). They and
      everything their `.app` files in the OTP tree need, transitively, are
      never stripped.
    * `:required_closure` — an already-resolved required set. Android release
      staging uses this so pruning and the final slim pass cannot disagree
      about optional edges.
    * `:strip_extra_prefixes` — additional OTP lib prefixes to drop on top of
      the default list. Atoms or strings. Explicit, so it wins over
      `:required_apps`.
    * `:keep_prefixes` — prefixes to KEEP even if in the default strip list.
      Lets a specific app opt back into a stripped lib.
    * `:tmp_dir` — where the staging copy of the tree is made (default
      `System.tmp_dir!/0`). It is removed when the build returns or raises.
  """
  @spec build(Path.t(), Path.t(), keyword) ::
          {:ok, map} | {:error, term}
  def build(source_otp_tree, target_zip_path, opts \\ []) do
    with :ok <- check_source(source_otp_tree) do
      tmp_dir = Keyword.get_lazy(opts, :tmp_dir, &System.tmp_dir!/0)
      staging = Path.join(tmp_dir, "mob_otp_zip_#{:erlang.unique_integer([:positive])}")

      # Removed however the build ends: success, an error tuple from any
      # step, or a raise.
      try do
        with {:ok, kept_required} <- stage_and_strip(source_otp_tree, staging, opts),
             {:ok, info} <- zip_staging(staging, target_zip_path) do
          original_kb = du_kb(source_otp_tree)

          {:ok,
           info
           |> Map.put(:original_size_kb, original_kb)
           |> Map.put(:kept_required, kept_required)}
        end
      after
        File.rm_rf(staging)
      end
    end
  end

  @doc """
  Returns the list of OTP lib name prefixes that are stripped by default.
  Public so tests can assert the policy without re-importing the module-private list.
  """
  @spec default_stripped_prefixes() :: [String.t()]
  def default_stripped_prefixes, do: @stripped_lib_prefixes

  defp check_source(path) do
    cond do
      not File.dir?(path) ->
        {:error, "OTP source tree not a directory: #{path}"}

      not erts_in?(path) ->
        {:error, "no erts-*/ directory under #{path} — not an OTP runtime tree?"}

      true ->
        :ok
    end
  end

  defp erts_in?(path) do
    case File.ls(path) do
      {:ok, entries} -> Enum.any?(entries, &String.starts_with?(&1, "erts-"))
      _ -> false
    end
  end

  defp stage_and_strip(source, staging, opts) do
    File.rm_rf!(staging)
    File.mkdir_p!(staging)

    case System.cmd("cp", ["-R", source <> "/.", staging], stderr_to_stdout: true) do
      {_, 0} ->
        # slim: false ships the OTP tree untouched. Required for apps that run
        # arbitrary user code at runtime (e.g. an embedded Livebook host doing
        # Mix.install) — we can't know which OTP libs (inets, ssl, xmerl,
        # runtime_tools, …) a user's deps will need, so stripping any is unsafe.
        if Keyword.get(opts, :slim, true), do: slim(staging, opts), else: {:ok, []}

      {out, _} ->
        {:error, "copy failed: #{out}"}
    end
  end

  defp slim(staging, opts) do
    {prefixes, kept_required} = compute_strip_set(staging, opts)

    with :ok <- strip_apple_double(staging),
         :ok <- strip_otp_libs(staging, prefixes),
         :ok <- strip_standalone_execs(staging),
         :ok <- strip_static_archives(staging),
         :ok <- strip_source_and_headers(staging),
         :ok <- strip_beam_chunks(staging) do
      {:ok, kept_required}
    end
  end

  # macOS AppleDouble files (`._<name>`, resource forks written by a macOS
  # `tar` without COPYFILE_DISABLE=1), next to almost every file of mob's OTP
  # tarballs: 937 `._*.beam` alone. Nothing reads them, and the beam strip
  # below would take each `._*.beam` for a broken BEAM.
  defp strip_apple_double(staging) do
    find_delete(staging, ["-name", "._*", "-exec", "rm", "-rf", "{}", "+"], "AppleDouble files")
  end

  # `find <staging> <args>` run for its deletions; a failure is an error tuple
  # naming what was being removed, never a MatchError.
  defp find_delete(staging, args, what) do
    case System.cmd("find", [staging | args], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {out, code} ->
        {:error, "removing #{what} failed (find exited #{code}): #{String.trim(out)}"}
    end
  end

  # Sources, headers and documentation: read at build time, never by a
  # running BEAM. Same logic as iOS release.ex's strip pass, plus the erts
  # and lib docs it misses.
  @build_time_dirs ~w(
    lib/*/src lib/*/include lib/*/doc
    erts-*/src erts-*/include erts-*/doc erts-*/man
    usr/include
  )

  defp strip_source_and_headers(staging) do
    for pattern <- @build_time_dirs,
        dir <- Path.wildcard(Path.join(staging, pattern)),
        do: File.rm_rf!(dir)

    :ok
  end

  # OTP 29's significant chunks plus `Attr` (the runtime also understands the
  # optional `CInf` and `LocT`, which are dropped). Mix.Release.strip_beam/2
  # cannot express this exact set: its `:keep` option adds to the build host's
  # `:beam_lib.significant_chunks/0`, which its docs allow to change. A chunk
  # absent from a module is skipped.
  @runtime_chunks ~w(Atom AtU8 Attr Code StrT ImpT ExpT FunT LitT Line Type Meta Recs DbgB)

  @doc false
  @spec runtime_chunks() :: [String.t()]
  def runtime_chunks, do: @runtime_chunks

  # Strip optional chunks (Dbgi/Docs/ExCk...) from every shipped .beam, the
  # app's flat `<app>/` directory included, keeping exactly the chunks the
  # device runtime understands. Drops ~30-60% per .beam. A failure is returned,
  # never ignored: the old pass ran
  # `beam_lib:strip_release/1` under `catch`, which stopped at the first
  # AppleDouble file and left every BEAM unstripped without a word.
  defp strip_beam_chunks(staging) do
    failures =
      staging
      |> Path.join("**/*.beam")
      |> Path.wildcard(match_dot: false)
      |> Enum.flat_map(fn path ->
        with {:ok, binary} <- File.read(path),
             {:ok, stripped} <- strip_beam(binary),
             :ok <- File.write(path, stripped) do
          []
        else
          error -> [{Path.relative_to(path, staging), error}]
        end
      end)

    case failures do
      [] ->
        :ok

      _ ->
        {:error,
         "could not strip #{length(failures)} BEAM file(s), first: " <>
           inspect(Enum.take(failures, 5))}
    end
  end

  @doc false
  @spec strip_beam(binary(), [String.t()]) ::
          {:ok, binary()} | {:error, module(), term()}
  def strip_beam(binary, chunk_names \\ @runtime_chunks) do
    chunks = Enum.map(chunk_names, &String.to_charlist/1)

    case :beam_lib.chunks(binary, chunks, [:allow_missing_chunks]) do
      {:ok, {_, present}} ->
        :beam_lib.build_module(for {name, chunk} <- present, is_binary(chunk), do: {name, chunk})

      {:error, _, _} = error ->
        error
    end
  end

  # Returns {prefixes to strip, default prefixes kept because the app needs
  # them}. Precedence, low to high: the default list, minus the app's required
  # closure, plus :strip_extra_prefixes, minus :keep_prefixes.
  defp compute_strip_set(staging, opts) do
    extra = opts |> Keyword.get(:strip_extra_prefixes, []) |> Enum.map(&to_string/1)
    keep = opts |> Keyword.get(:keep_prefixes, []) |> Enum.map(&to_string/1)

    required =
      case Keyword.fetch(opts, :required_closure) do
        {:ok, closure} -> MapSet.new(closure, &to_string/1)
        :error -> MobDev.OtpRequiredApps.closure(staging, Keyword.get(opts, :required_apps, []))
      end

    {kept_required, defaults} = Enum.split_with(@stripped_lib_prefixes, &(&1 in required))
    {(defaults ++ extra) -- keep, kept_required -- extra}
  end

  defp strip_otp_libs(staging, prefixes) do
    lib_dir = Path.join(staging, "lib")

    case File.ls(lib_dir) do
      {:ok, entries} ->
        for entry <- entries,
            Enum.any?(prefixes, &String.starts_with?(entry, &1 <> "-")) do
          File.rm_rf!(Path.join(lib_dir, entry))
        end

        :ok

      _ ->
        :ok
    end
  end

  defp strip_standalone_execs(staging) do
    Path.wildcard(Path.join(staging, "lib/*/priv/bin/*"))
    |> Enum.each(&File.rm_rf!/1)

    Path.wildcard(Path.join(staging, "erts-*/bin/*"))
    |> Enum.each(&File.rm_rf!/1)
  end

  defp strip_static_archives(staging) do
    find_delete(staging, ["-type", "f", "-name", "*.a", "-delete"], "static archives")
  end

  defp zip_staging(staging, target_zip_path) do
    target_zip_path = Path.expand(target_zip_path)
    File.mkdir_p!(Path.dirname(target_zip_path))
    File.rm(target_zip_path)

    with {_, 0} <-
           System.cmd("zip", ["-9rq", target_zip_path, "."], cd: staging, stderr_to_stdout: true),
         {:ok, zipped} <- count_files(staging) do
      zip_size_kb = div(File.stat!(target_zip_path).size, 1024)
      {:ok, %{zipped_files: zipped, zip_size_kb: zip_size_kb}}
    else
      {:error, _} = error -> error
      {out, code} -> {:error, "zip failed (#{code}): #{out}"}
    end
  end

  @doc false
  @spec count_files(Path.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def count_files(dir) do
    case System.cmd("find", [dir, "-type", "f"], stderr_to_stdout: true) do
      {out, 0} ->
        {:ok, out |> String.split("\n", trim: true) |> length()}

      {out, code} ->
        {:error, "counting the zipped files failed (find exited #{code}): #{String.trim(out)}"}
    end
  end

  defp du_kb(path) do
    case System.cmd("du", ["-sk", path], stderr_to_stdout: true) do
      {out, 0} ->
        out |> String.split() |> List.first() |> String.to_integer()

      _ ->
        0
    end
  end
end
