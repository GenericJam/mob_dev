# `mix mob.release` refuses app code that calls a test-harness NIF
- Date: 2026-12-04
- Status: accepted

## Context

ChoirCoach's TestFlight builds quit on launch (MOB-517): its root screen
called `:mob_nif.screen_info/0`, which iOS release builds compiled out with
the test harness. Every development build has the harness, so every
`mix mob.deploy` test passed. mob now ships `screen_info` in release builds,
but the other harness NIFs (`tap_xy/2`, `ui_tree/0`, `screenshot/3`, ...) stay
out by design, and nothing stopped an app from calling one.

The options were a warning in development builds when app code (not Mob.Test
over RPC) calls one, a test helper, or a check at release time.

## Decision

`mix mob.release` checks, after compiling and before building, and fails
naming each caller (module, function, file and line).

- **Where the list lives:** mob, as the `-harness_nifs` attribute of
  `mob_nif`, next to the NIF declarations it describes. mob's test pins it to
  the iOS `#if !MOB_RELEASE` table; Android gates the same set (MOB-510).
  mob_dev reads it from the app's compiled `mob_nif.beam` with `:beam_lib`,
  without loading the module (its `on_load` needs the native library), so
  the list always matches the mob the app ships, and mob_dev keeps no copy.
  A mob without the attribute gets a notice that the check could not run.
- **What is scanned:** the app's own BEAMs (`Mix.Project.compile_path/0`).
  Dependencies are not: `Mob.Test` calls these by design, and dev tools
  depend on them too. App code kept in a path dependency is therefore not
  scanned either; that gap is accepted rather than guessing which path
  dependencies are the app's.
- **How:** `:beam_disasm` on each module, collecting `:mob_nif` calls and
  external-fun literals (`&:mob_nif.tap/1` is a literal, not an import, so
  the imports chunk alone misses it). A call through a computed module or
  function is not seen.
- **Opt-ins:** `screenshot/3` passes for `--ios` when
  `ios_release_screenshot: true` ships it.

A development-build warning was rejected: it fires only when the code path
runs, and only if someone reads the log; the failure is at release, so the
check belongs there, and it costs nothing at runtime. No flag skips the
check. Code can survive the call (Android returns an error tuple, and the
iOS raise can be rescued), but whatever the call was for does not work in
the shipped app, and refusing is what would have caught ChoirCoach's case.
Add an allowlist if a real app needs one.

## Consequences

- A release whose app code calls a harness NIF, even in a branch that never
  runs, does not build until the call is removed.
- A new harness NIF must be added to `-harness_nifs` with its gate; mob's
  `Mob.HarnessNifsTest` fails until it is (iOS).
