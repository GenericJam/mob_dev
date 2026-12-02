# Optional applications ship when compiled; mob.exs can exclude some on Android release

- Date: 2026-12-01
- Status: accepted
- Issue: GenericJam/mob_dev#166 (split out of it)

## Context

`MobDev.HotPush.runtime_lib_names/1` decides which libs reach the device on
hot pushes and Android deploys and releases, which OTP libs the slim passes
keep (iOS included), and which deps `MobDev.Plugin.NifActivation` treats as
plugins. iOS native builds and releases copy every compiled BEAM regardless.
It walks the `.app` files under the build path and follows
`optional_applications` like other applications, as `mix release` does
(`Mix.Release.load_app/7` takes an optional app whenever it is on the code
path).

An app built for the Play Store with `MIX_ENV=prod` keeps mob_dev in `:prod`
(`only: [:dev, :prod], runtime: false`). mob_dev's own dependencies are then
compiled, and some ship through optional edges: `igniter`, `sourceror` and
`ex_ast` through `gettext_sigils`, `plug` through `req`.

A first fix stopped following optional applications altogether. That is a
regression: Phoenix and LiveView list `jason` (Phoenix also `bandit`) as
optional, and apps call `Jason` without declaring it (`ecto_sqlite3` with a
`:map` column). Those apps got `UndefinedFunctionError` on the device. The
dependency graph can't separate the two cases: in several apps `jason` is
compiled only because mob_dev depends on it, just as `igniter` is.

## Decision

Keep following optional applications by default. A `mob.exs` key,
`exclude_optional_apps`, names apps not to follow through an *optional* edge
**on Android release builds (`mix mob.release --android`,
`target: :android_release`) only**. What only an excluded app needs is not
reached either. An excluded app still ships if something requires it (not
optionally) or the project depends on it. Every excluded app that is compiled
and left out is printed, naming the apps that list it as optional. A listed
name that still ships because something requires it is printed too, and one
never met on an optional edge (a misspelled name) is printed as a warning.
Each notice prints once per process and project directory. `mob.exs` is read
through `MobDev.Config.load_mob_config/0` without a file-digest cache, so
`import_config` files such as `mob.local.exs` never go stale in long-lived
processes, and invalid `exclude_optional_apps` values raise only on Android
release where the key takes effect.

The Android native build stages non-OTP deps (`pythonx`, `nx_eigen`, `fine`)
directly into the shared cached OTP tree, and the runtime tarball ships its
own `exqlite-*`. `ReleaseAndroid` copies that tree to a staging directory and
prunes every non-OTP, non-Elixir `lib/<app>-*` entry outside the release's
runtime closure directly from the staged contents (preserving OTP/Elixir
libraries and `nx_eigen`'s `fine` companion when `nx_eigen` ships), without
relying on the current Mix `_build` directory and without touching the shared
cache. Stale apps left in the shared cache by another project or a removed dep
therefore neither ship in `otp.zip` nor keep OTP libs such as `inets` alive in
the slim pass. Optional edges retain only apps compiled in the current build or
apps supplied by the bundled OTP/Elixir runtime. Staging cleanup and the final
slim pass consume the same optional-aware closure; exclusions of optional OTP
apps therefore also apply with `--no-slim`, while required roots and NxEigen's
implicit (non-optional) `fine` companion remain protected.

Development deploys/pushes/watchers on both platforms and all iOS builds and
releases ignore `exclude_optional_apps` (`target: :dev`, `:ios`,
`:ios_release`), retain pre-existing runtime semantics, and print once when
the key is set. `MobDev.OtpRequiredApps.for_project/2` requires an explicit
target (`:dev | :ios | :ios_release | :android_release`) so slimming and what
ships cannot drift apart, and `NativeBuild.prepare_plugin_build_state!/1`
forwards the target to `MobDev.Plugin.NifActivation` so the inactive-NIF
warning reflects what that path actually ships.

## Consequences

- Nothing changes for an app that doesn't set the key, and development deploys,
  hot pushes and all iOS paths are unchanged even when the key is set.
- Excluding an app the Android release does call fails at that call on the
  device, as any missing module would. Development builds do not enforce or
  reproduce `exclude_optional_apps`; verify exclusions on an Android release
  build.
- Shared `~/.mob/cache/otp-android-*` directories remain untouched while
  `otp.zip` drops unshipped third-party staged apps and the OTP libs only they
  required.

Correction recorded 2026-12-02: the earlier version of this record applied
`exclude_optional_apps` to every non-iOS `runtime_lib_names/1` call (hot
pushes and Android dev deploys included) and claimed in Consequences that an
Android dev build therefore matched the release. That claim was false: Android
`--native` dev deploys push the cached OTP runtime tree unpruned and unslimmed,
and incremental BEAM deploys do not delete previously pushed modules on the
device. Narrowing the key to `mix mob.release --android` aligns the contract
with the only path that packages a clean, slimmed `otp.zip`. Two defects in
the earlier implementation were corrected at the same time: `ReleaseAndroid`'s
staging prune checked `_build/lib/<app>/ebin`, which left stale `pythonx` /
`nx_eigen` / `fine` entries from the shared OTP cache in `otp.zip` whenever
they were absent from the current build directory, and `HotPush` cached
`exclude_optional_apps` by `mob.exs`'s MD5 alone, missing edits to imported
files such as `mob.local.exs`.
