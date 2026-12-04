defmodule MobDev.AppOrientation do
  @moduledoc """
  The app's orientations on both platforms, from one `mob.exs` key:

      config :mob_dev, orientations: :portrait   # or :landscape, :all

  * iOS — the iPhone `UISupportedInterfaceOrientations` of the built bundle
    (`MobDev.IosLayoutPlist`; iPad always declares all four). `:portrait`
    is both portrait orientations, `:landscape` both landscape ones.
  * Android — `android:screenOrientation` on the activity the launcher opens
    in `android/app/src/main/AndroidManifest.xml`: `:portrait` is
    `userPortrait` and `:landscape` `userLandscape` (either way up, following
    the sensor unless the user locked rotation, as on iOS); `:all` removes the
    attribute, so the activity rotates as the system allows. The dev build
    (`mix mob.deploy --native`) and `mix mob.release --android` stamp it
    every time.

  Unset leaves both platforms' files as written. `ios_orientations`, the
  older iOS-only key, still works; set with `orientations` it has to agree,
  and the build refuses a mismatch rather than pick one.

  Android 16 ignores `android:screenOrientation` on large screens
  (smallest width 600 dp and up) for apps targeting SDK 36 or higher, as
  iPadOS does for resizable apps.
  """

  @values [:all, :portrait, :landscape]
  @android %{portrait: "userPortrait", landscape: "userLandscape"}
  @attribute "android:screenOrientation"

  @doc """
  The orientation `mob.exs` asks for: `orientations`, or `ios_orientations`
  when only that is set and `platform` is `:ios`. `{:ok, nil}` when unset.
  """
  @spec setting(keyword(), :ios | :android) ::
          {:ok, :all | :portrait | :landscape | nil} | {:error, String.t()}
  def setting(cfg, platform) do
    shared = cfg[:orientations]
    ios = cfg[:ios_orientations]

    cond do
      shared != nil and shared not in @values ->
        {:error,
         "mob.exs orientations must be :all, :portrait or :landscape, got #{inspect(shared)}"}

      shared != nil and ios != nil and ios != shared ->
        {:error,
         "mob.exs sets orientations: #{inspect(shared)} and ios_orientations: #{inspect(ios)}. " <>
           "orientations covers iOS too: remove ios_orientations"}

      platform == :ios and shared == nil ->
        {:ok, ios}

      true ->
        {:ok, shared}
    end
  end

  @doc """
  `manifest` with the launcher's activity set to `orientation` (`nil` leaves
  it as is). Idempotent. Raises `Mix.Error` when there is no launcher
  activity to set.
  """
  @spec android_manifest(String.t(), :all | :portrait | :landscape | nil) :: String.t()
  def android_manifest(manifest, nil), do: manifest

  def android_manifest(manifest, orientation) do
    case MobDev.UrlSchemes.main_activity_tag(manifest) do
      {:ok, start, tag} ->
        patched = tag |> without_attribute() |> with_value(@android[orientation])
        before = binary_part(manifest, 0, start)

        rest =
          binary_part(
            manifest,
            start + byte_size(tag),
            byte_size(manifest) - start - byte_size(tag)
          )

        before <> patched <> rest

      {:error, problem} ->
        Mix.raise(
          "mob.exs orientations is set, but AndroidManifest.xml has no activity to set it on " <>
            "(#{inspect(problem)}): the launcher <activity> (MAIN + LAUNCHER intent filter), or " <>
            "the android:targetActivity of a launcher <activity-alias>"
        )
    end
  end

  defp without_attribute(tag) do
    Regex.replace(Regex.compile!(~S{\s+} <> @attribute <> ~S{\s*=\s*(["']).*?\1}, "s"), tag, "")
  end

  defp with_value(tag, nil), do: tag

  # On a line of its own after the first when the tag spans several, with the
  # indentation of the attribute that follows; before `>` otherwise.
  defp with_value(tag, value) do
    attribute = ~s(#{@attribute}="#{value}")

    case String.split(tag, "\n", parts: 3) do
      [first, second | rest] ->
        [indent] = Regex.run(Regex.compile!("^\\s*"), second)
        Enum.join([first, indent <> attribute, second | rest], "\n")

      [single] ->
        Regex.replace(Regex.compile!("(\\s*)(/?>)$"), single, " " <> attribute <> "\\1\\2")
    end
  end

  @doc """
  Applies `android_manifest/2` with `mob.exs`'s setting to the manifest at
  `path`, writing only when it changed. Unset does nothing. Raises
  `Mix.Error` on an invalid setting or a missing manifest.
  """
  @spec apply_android_manifest!(Path.t(), keyword()) :: :ok
  def apply_android_manifest!(path, cfg) do
    case setting(cfg, :android) do
      {:ok, nil} ->
        :ok

      {:ok, orientation} ->
        content =
          case File.read(path) do
            {:ok, content} ->
              content

            {:error, reason} ->
              Mix.raise(
                "mob.exs orientations is set but #{path} can't be read (#{:file.format_error(reason)})"
              )
          end

        patched = android_manifest(content, orientation)
        if patched != content, do: File.write!(path, patched)
        :ok

      {:error, message} ->
        Mix.raise(message)
    end
  end
end
