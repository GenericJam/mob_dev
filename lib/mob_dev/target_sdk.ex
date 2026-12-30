defmodule MobDev.TargetSdk do
  @moduledoc """
  Reads an Android app's `targetSdk` and compares it with Google Play's
  target API level requirement for new apps and app updates (MOB-619).

  Play rejects an upload whose `targetSdk` is below the requirement in force
  on the day of the upload, so an app generated before mob_new moved its
  template forward builds and runs but can no longer ship an update. The
  Gradle files are app-owned, so `mix mob.doctor` reports and never rewrites
  them (see `decisions/2026-08-25-detect-dont-autopatch-native-source.md`).

  Read from `android/app/build.gradle` or `android/app/build.gradle.kts`:
  `targetSdk 37`, `targetSdk = 37`, `targetSdkVersion 37` and
  `targetSdk(37)`, on their own line, outside `//` and `/* … */` comments
  (an upgraded app may keep its old value in one). A value that isn't a literal
  (`targetSdk libs.versions.target.get()`) is not guessed. When the file sets
  several (product flavors), the lowest counts: that is the upload Play
  rejects first.
  """

  @build_files ~w(android/app/build.gradle android/app/build.gradle.kts)

  # Play's requirement for new apps and app updates on phones and tablets:
  # {in force from, minimum targetSdk}, oldest first. Source:
  # https://developer.android.com/google/play/requirements/target-sdk
  @play_requirements [{~D[2026-08-31], 36}, {~D[2027-08-31], 37}]

  @typedoc "What `check/2` found, with the project-relative file it read."
  @type finding ::
          {:below, Path.t(), pos_integer(), %{level: pos_integer(), since: Date.t()}}
          | {:meets, Path.t(), pos_integer(), %{level: pos_integer(), since: Date.t()} | nil}

  @doc """
  The finding for the Android app under `root` on `today`, or `nil` when there
  is no app build file or it sets no literal `targetSdk`.

  `{:below, file, target, requirement}` when Play already requires more;
  `{:meets, file, target, next}` otherwise, where `next` is the next announced
  requirement the app doesn't meet yet (or `nil`).
  """
  @spec check(Path.t(), Date.t()) :: finding() | nil
  def check(root, today \\ Date.utc_today()) do
    with {rel, target} <- read(root) do
      {in_force, upcoming} =
        Enum.split_with(@play_requirements, fn {since, _} -> Date.compare(since, today) != :gt end)

      current = in_force |> List.last() |> requirement()
      next = upcoming |> Enum.find(fn {_, level} -> level > target end) |> requirement()

      if current && target < current.level,
        do: {:below, rel, target, current},
        else: {:meets, rel, target, next}
    end
  end

  @doc "The first app build file under `root` with a literal `targetSdk`, and its lowest value."
  @spec read(Path.t()) :: {Path.t(), pos_integer()} | nil
  def read(root) do
    pattern = Regex.compile!("(?m)^\\s*targetSdk(?:Version)?\\s*(?:=\\s*|\\(\\s*|\\s)(\\d+)\\b")

    Enum.find_value(@build_files, fn rel ->
      with {:ok, content} <- File.read(Path.join(root, rel)),
           source = MobDev.GradleSource.strip_comments(content),
           [_ | _] = matches <- Regex.scan(pattern, source, capture: :all_but_first) do
        {rel, matches |> Enum.map(fn [n] -> String.to_integer(n) end) |> Enum.min()}
      else
        _ -> nil
      end
    end)
  end

  defp requirement(nil), do: nil
  defp requirement({since, level}), do: %{level: level, since: since}
end
