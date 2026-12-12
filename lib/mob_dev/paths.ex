defmodule MobDev.Paths do
  @moduledoc """
  Resolution helpers for paths Mob writes to outside the project tree.

  Centralised here so the deployer, the build script, the iOS simulator
  app's `mob_beam.m`, the cache-listing task, and the doctor all agree on
  one answer.
  """

  @doc """
  Root of Mob's download cache (OTP tarballs, MLX, Python, plugin prebuilts).

  `MOB_CACHE_DIR` if set and non-empty, else `~/.mob/cache`. The result is
  normalised to forward slashes: on Windows `HOME`/`MOB_CACHE_DIR` usually
  hold `C:\\Users\\...`, and `Path.wildcard/1` treats `\\` as an escape, so
  globbing for `erts-*` under an unnormalised root matches nothing.
  """
  @spec cache_root() :: String.t()
  def cache_root do
    case System.get_env("MOB_CACHE_DIR") do
      dir when dir in [nil, ""] -> Path.join([System.user_home!(), ".mob", "cache"])
      dir -> dir
    end
    |> normalize_dir(:os.type())
  end

  @doc false
  # Public for testability: lets tests exercise the Windows branch on any host.
  @spec normalize_dir(String.t(), {atom(), atom()}) :: String.t()
  def normalize_dir(dir, {:win32, _}), do: dir |> String.replace("\\", "/") |> Path.expand()
  def normalize_dir(dir, _os), do: Path.expand(dir)

  @doc """
  Returns the directory where the iOS simulator's OTP runtime lives.

  Resolution order:

    1. `MOB_SIM_RUNTIME_DIR` env var if set
    2. `~/.mob/runtime/ios-sim` (new default — managed by `mix mob.cache`)
    3. `/tmp/otp-ios-sim` (legacy fallback for projects whose `ios/build.sh`
       was generated before the env-var-aware template)

  The third branch is the back-compat path: a project's `ios/build.sh` is
  generated once at project creation and kept thereafter, so old projects
  still write the OTP runtime to `/tmp/otp-ios-sim`. We detect that case
  by looking inside the project's own `ios/build.sh` for the
  `MOB_SIM_RUNTIME_DIR` token. If it's missing, the project hasn't been
  regenerated against the new mob_new template and we honor its old
  hardcoded path so `mix mob.deploy` keeps working.

  When `:project_dir` is passed, the build.sh-presence check uses that
  directory; otherwise it uses `File.cwd!/0`. Pure of side effects.
  """
  @spec sim_runtime_dir(keyword()) :: String.t()
  def sim_runtime_dir(opts \\ []) do
    project_dir = Keyword.get(opts, :project_dir, File.cwd!())

    cond do
      env = System.get_env("MOB_SIM_RUNTIME_DIR") ->
        env

      build_sh_aware?(project_dir) ->
        default_runtime_dir()

      build_zig?(project_dir) ->
        # Zig-based iOS builds (ios/build.zig, no ios/build.sh) sync the runtime
        # to default_runtime_dir() in sync_otp_runtime_sim. The launcher must
        # agree, or the sim looks in /tmp/otp-ios-sim and boots a non-existent
        # runtime ("elixir.app not found"). Match the staging path.
        default_runtime_dir()

      true ->
        legacy_tmp_path()
    end
  end

  @doc false
  @spec build_zig?(String.t()) :: boolean()
  def build_zig?(project_dir) do
    File.exists?(Path.join([project_dir, "ios", "build.zig"]))
  end

  @doc """
  The new default runtime path — under `~/.mob/runtime/` so `mix mob.cache`
  can list and clear it the same way it handles the OTP cache.
  """
  @spec default_runtime_dir() :: String.t()
  def default_runtime_dir do
    Path.join([System.user_home!(), ".mob", "runtime", "ios-sim"])
  end

  @doc """
  The pre-runtime-dir-relocation path. Old `ios/build.sh` scripts hardcode
  this; we keep recognising it so existing projects keep deploying.
  """
  @spec legacy_tmp_path() :: String.t()
  def legacy_tmp_path, do: "/tmp/otp-ios-sim"

  @doc """
  True when the project's `ios/build.sh` was generated from a template that
  knows about `MOB_SIM_RUNTIME_DIR` (mob_new ≥ 0.1.20). False if the file
  is missing or predates the env-var support.
  """
  @spec build_sh_aware?(String.t()) :: boolean()
  def build_sh_aware?(project_dir) do
    path = Path.join([project_dir, "ios", "build.sh"])

    case File.read(path) do
      {:ok, content} -> String.contains?(content, "MOB_SIM_RUNTIME_DIR")
      _ -> false
    end
  end
end
