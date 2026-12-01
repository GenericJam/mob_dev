# Optional applications ship when compiled; mob.exs can exclude some

- Date: 2026-12-01
- Status: accepted
- Issue: GenericJam/mob_dev#166 (split out of it)

## Context

`MobDev.HotPush.runtime_lib_names/0` decides which libs reach the device on
hot pushes and Android native builds and releases, which OTP libs the slim
passes keep (iOS included), and which deps `MobDev.Plugin.NifActivation`
treats as plugins. iOS native builds and releases copy every compiled BEAM
regardless. It walks the `.app` files
under the build path and follows `optional_applications` like other
applications, as `mix release` does (`Mix.Release.load_app/7` takes an
optional app whenever it is on the code path).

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

Keep following optional applications. A `mob.exs` key,
`exclude_optional_apps`, names apps not to follow through an *optional* edge.
What only an excluded app needs is not reached either. An excluded app still
ships if something requires it (not optionally) or the project depends on it.
Every excluded app that is compiled and left out is printed once per VM (a
`:persistent_term` flag per app, since `runtime_lib_names/0` runs several
times per command), naming the apps that list it as optional.

## Consequences

- Nothing changes for an app that doesn't set the key.
- Excluding an app the device does call fails at that call, as any missing
  module would. The printed line makes that traceable.
- The list applies everywhere `runtime_lib_names/0` does, hot pushes
  included, so an Android dev build matches the release.
- iOS builds still ship excluded apps' BEAMs, because they copy every
  compiled `ebin`. Making them follow `runtime_lib_names/0` is separate work.
