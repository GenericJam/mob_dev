defmodule MobDev.OtpRequiredApps do
  @moduledoc """
  The applications a Mob app needs at runtime, so no slim pass strips one.

  Every slim pass (`MobDev.OtpAssetBundle` for the Android release, the iOS
  release script in `MobDev.Release`, `MobDev.OtpAudit.Slim` for
  `mix mob.deploy --slim`) drops whole OTP libs from the bundled runtime. If a
  shipped app lists a dropped lib in its `.app` `applications` or
  `included_applications`, starting that app fails on the device, e.g.
  `{:inets, {~c"no such file or directory", ~c"inets.app"}}`. Debug deploys
  ship the full OTP tree, so the failure only shows in release builds.

  The closure starts from the project's runtime dependency set
  (`MobDev.HotPush.runtime_lib_names/1`, which walks the `.app` files under
  `_build`) and continues through the `.app` files of the OTP tree being
  bundled, so an OTP lib needed only by another OTP lib is kept as well.
  """

  @doc """
  Every app the current Mix project needs at runtime for `target`, resolved
  against the OTP tree at `otp_tree`. A slim pass must not strip any name in
  it.

  `target` is required so that no slim pass can omit it by accident: only
  `:android_release` applies `mob.exs`'s `exclude_optional_apps`; development
  and iOS targets (`:dev`, `:ios`, `:ios_release`) ship every compiled app and
  keep the OTP libs those apps need too (see `MobDev.HotPush.runtime_lib_names/1`).
  """
  @spec for_project(Path.t(), :dev | :ios | :ios_release | :android_release) ::
          MapSet.t(String.t())
  def for_project(otp_tree, target)
      when target in [:dev, :ios, :ios_release, :android_release],
      do: closure(otp_tree, MobDev.HotPush.runtime_lib_names(target: target))

  @doc """
  `seeds` plus every app they need, transitively, through the
  `lib/*/ebin/*.app` files of `otp_tree`. Names with no `.app` in the tree are
  kept as they are.
  """
  @spec closure(Path.t(), Enumerable.t(), keyword()) :: MapSet.t(String.t())
  def closure(otp_tree, seeds, opts \\ []) do
    index =
      otp_tree
      |> Path.join("lib/*/ebin/*.app")
      |> Path.wildcard()
      |> Enum.flat_map(fn app_file ->
        case read_app(app_file) do
          {:ok, name, required, optional} -> [{name, {required, optional}}]
          :error -> []
        end
      end)
      |> Map.new()

    excluded = opts |> Keyword.get(:exclude_optional_apps, []) |> MapSet.new(&to_string/1)

    available =
      case Keyword.fetch(opts, :available_optional_apps) do
        {:ok, apps} -> MapSet.new(apps, &to_string/1)
        :error -> :all
      end

    expand(MapSet.new(seeds, &to_string/1), index, excluded, available)
  end

  @doc """
  The apps the `.app` file at `path` needs, split as `{required, optional}`:
  `required` are its `applications` and `included_applications` not listed
  in `optional_applications`, `optional` are those that are. Both `[]` when
  the file can't be read.
  """
  @spec split_app_dependencies(Path.t()) :: {[String.t()], [String.t()]}
  def split_app_dependencies(path) do
    case read_app(path) do
      {:ok, _name, required, optional} -> {required, optional}
      :error -> {[], []}
    end
  end

  # `{:ok, name, required, optional}` for the `.app` file at `path`, the apps
  # as strings (see split_app_dependencies/1), or `:error`.
  defp read_app(path) do
    case :file.consult(String.to_charlist(path)) do
      {:ok, [{:application, name, props}]} when is_list(props) ->
        optional = list_prop(props, :optional_applications)

        {opt, req} =
          (list_prop(props, :applications) ++ list_prop(props, :included_applications))
          |> Enum.split_with(&(&1 in optional))

        {:ok, to_string(name), Enum.map(req, &to_string/1), Enum.map(opt, &to_string/1)}

      _ ->
        :error
    end
  end

  # A malformed (non-list) value reads as [] rather than raising mid-build.
  defp list_prop(props, key) do
    case Keyword.get(props, key, []) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp expand(set, index, excluded, available) do
    new =
      set
      |> Enum.flat_map(fn app ->
        {required, optional} = Map.get(index, app, {[], []})

        followed =
          optional
          |> Enum.reject(&MapSet.member?(excluded, &1))
          |> Enum.filter(&optional_available?(&1, available))

        required ++ followed
      end)
      |> MapSet.new()
      |> MapSet.difference(set)

    if MapSet.size(new) == 0,
      do: set,
      else: expand(MapSet.union(set, new), index, excluded, available)
  end

  defp optional_available?(_app, :all), do: true
  defp optional_available?(app, available), do: MapSet.member?(available, app)
end
