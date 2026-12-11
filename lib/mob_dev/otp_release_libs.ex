defmodule MobDev.OtpReleaseLibs do
  @moduledoc """
  Which OTP libs a release keeps, per platform.

  `mix mob.release` drops whole OTP libs from the bundled runtime: those no
  Mob app uses (`megaco`, `wx`, `snmp`, ...), unless the app needs them. The
  Android release does it in `MobDev.OtpAssetBundle`, the iOS release in its
  generated script (`MobDev.Release`), and `mix mob.security_scan` must
  know the result, so that an advisory for a lib the release leaves out is
  not reported as shipped. All three ask this module.

  The strip set of a release is, from low to high precedence:

    1. the platform's default list (`default_stripped/1`);
    2. minus the libs the app needs: its runtime dependency closure through
       the `.app` files of the OTP tree (`required/3`);
    3. plus `:strip_extra_prefixes` (mob.exs's `android_strip_extra_prefixes`
       on Android);
    4. minus `:keep_prefixes`.

  iOS strips more by default than Android: `common_test`, `mnesia`,
  `eldap`, `odbc` and `ssh` are dropped there and kept on Android. Neither
  strips `compiler`: `Ecto.Migrator` compiles `.exs` migrations on the
  device. `MobDev.OtpAudit.Slim` (`mix mob.deploy --slim`, development
  builds) keeps its own baseline.

  A release built with `--no-slim` strips nothing.
  """

  alias MobDev.{HotPush, OtpAudit, OtpRequiredApps}

  @type platform :: :android | :ios

  @android ~w(
    megaco runtime_tools erl_interface os_mon wx et eunit
    observer debugger diameter edoc tools snmp dialyzer
    syntax_tools parsetools xmerl reltool inets ftp tftp
  )

  @ios @android ++ ~w(common_test mnesia eldap odbc ssh)

  @doc """
  The OTP libs a `platform`'s release strips unless the app needs them.
  """
  @spec default_stripped(platform()) :: [String.t()]
  def default_stripped(:android), do: @android
  def default_stripped(:ios), do: @ios

  @doc """
  The platform a cached runtime tarball's platform is released as: every
  Android ABI is the Android release, the device and the simulator runtimes
  are the iOS release's.
  """
  @spec release_platform(atom()) :: platform()
  def release_platform(platform) when platform in [:ios_sim, :ios_device], do: :ios
  def release_platform(_android_abi), do: :android

  @doc """
  Every app the release needs, resolved against the OTP tree at `otp_tree`:
  `runtime_apps` (the project's runtime dependency set,
  `MobDev.HotPush.runtime_lib_names/1`) and what their `.app` files need,
  transitively.

  On Android, `:exclude_optional_apps` (mob.exs's) is not followed through an
  optional edge, and an optional app is followed only when it is in
  `runtime_apps` or bundled with the runtime. iOS follows every optional
  app: the release copies every compiled ebin.
  """
  @spec required(platform(), Path.t(), Enumerable.t(), keyword()) :: MapSet.t(String.t())
  def required(platform, otp_tree, runtime_apps, opts \\ [])

  def required(:android, otp_tree, runtime_apps, opts) do
    runtime_apps = MapSet.new(runtime_apps, &to_string/1)

    OtpRequiredApps.closure(otp_tree, runtime_apps,
      exclude_optional_apps: Keyword.get(opts, :exclude_optional_apps, []),
      available_optional_apps: MapSet.union(runtime_apps, OtpAudit.bundled_runtime_libs())
    )
  end

  def required(:ios, otp_tree, runtime_apps, _opts),
    do: OtpRequiredApps.closure(otp_tree, runtime_apps)

  @doc """
  The strip set: `{stripped, kept_required}`, where `stripped` is the list
  of OTP lib names the release removes and `kept_required` the default ones
  it keeps because they are in `required`. See the moduledoc for the
  precedence.

  Options: `:strip_extra_prefixes` and `:keep_prefixes`, lists of names
  (atoms or strings).
  """
  @spec strip_set(platform(), Enumerable.t(), keyword()) :: {[String.t()], [String.t()]}
  def strip_set(platform, required, opts \\ []) do
    required = MapSet.new(required, &to_string/1)
    extra = opts |> Keyword.get(:strip_extra_prefixes, []) |> Enum.map(&to_string/1)
    keep = opts |> Keyword.get(:keep_prefixes, []) |> Enum.map(&to_string/1)

    {kept_required, defaults} =
      platform |> default_stripped() |> Enum.split_with(&MapSet.member?(required, &1))

    {Enum.uniq(defaults ++ extra) -- keep, kept_required -- extra}
  end

  @doc """
  The OTP libs the current Mix project's `platform` release strips from the
  runtime at `otp_tree`, as `mix mob.release` would work them out now.

  Reads the project's build (`MobDev.HotPush.runtime_lib_names/1`) and
  mob.exs. Returns `{:error, reason}` when the project is not compiled for
  the current Mix env: the runtime dependency set would then be incomplete,
  and a lib the release keeps could be counted as stripped.

  Options, for tests: `:runtime_apps` instead of the project's build,
  `:mob_config` instead of mob.exs.
  """
  @spec release_stripped(platform(), Path.t(), keyword()) ::
          {:ok, MapSet.t(String.t())} | {:error, String.t()}
  def release_stripped(platform, otp_tree, opts \\ []) do
    cfg = Keyword.get_lazy(opts, :mob_config, &MobDev.Config.load_mob_config/0)
    exclude = if platform == :android, do: HotPush.parse_exclude_optional_apps(cfg), else: []
    extra = if platform == :android, do: android_extra(cfg), else: []

    with {:ok, runtime_apps} <- runtime_apps(platform, exclude, opts) do
      required = required(platform, otp_tree, runtime_apps, exclude_optional_apps: exclude)
      {stripped, _kept} = strip_set(platform, required, strip_extra_prefixes: extra)
      {:ok, MapSet.new(stripped)}
    end
  rescue
    e in Mix.Error -> {:error, Exception.message(e)}
  end

  defp android_extra(cfg),
    do: MobDev.ReleaseAndroid.strip_extra_prefixes!(cfg[:android_strip_extra_prefixes])

  defp runtime_apps(platform, exclude, opts) do
    case Keyword.fetch(opts, :runtime_apps) do
      {:ok, apps} ->
        {:ok, apps}

      :error ->
        with :ok <- project_compiled() do
          target = if platform == :android, do: :android_release, else: :ios_release

          {:ok,
           HotPush.runtime_lib_names(
             target: target,
             exclude_optional_apps: exclude,
             notify_ignored: false
           )}
        end
    end
  end

  defp project_compiled do
    app = to_string(Mix.Project.config()[:app])
    app_file = Path.join([Mix.Project.build_path(), "lib", app, "ebin", app <> ".app"])

    if File.regular?(app_file),
      do: :ok,
      else: {:error, "#{app} is not compiled for MIX_ENV=#{Mix.env()} (run `mix compile`)"}
  end
end
