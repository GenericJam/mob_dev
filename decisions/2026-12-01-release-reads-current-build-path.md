# Releases read the current Mix env's build path, not `_build/dev`

- Date: 2026-12-01
- Status: accepted
- Issue: GenericJam/mob_dev#166 (split out of it)

## Context

`mix mob.release` is meant to run under `MIX_ENV=prod`, so production config
applies and dev-only deps stay out. Mix then compiles into `_build/prod`. Several
release steps still had `_build/dev` hard-coded, a leftover from when releases
ran in `dev`:

- `ReleaseAndroid.add_exqlite!/1` globbed `_build/dev/lib/exqlite/ebin`. In a
  prod-only checkout the glob matched nothing and the function returned `:ok`:
  the AAB built, installed and crashed on the first SQLite call.
- `NativeBuild.install_nx_eigen_otp_lib/2` and the pythonx staging, both
  reached from `build_android_native/2`, staged `nx_eigen`, `fine` and
  `pythonx` from `_build/dev`, and `detect_dep_version/1` read versions there.
- `release_device.sh` (iOS) copied `_build/dev/lib/*/ebin` and exqlite from
  there, and `Release` wrote `mob_app_config.beam` into `_build/dev`.
- `AppFile.dep_version/1` fell back to `_build/dev/lib/<dep>/ebin/<dep>.app`.

When `_build/dev` happened to exist, these steps shipped stale dev BEAMs next
to prod ones instead of failing.

## Decision

Every release step reads `Mix.Project.build_path()`. The iOS script gets it as
`MOB_BUILD_PATH` and fails if it is unset or holds no compiled BEAM; it also
gets `MIX_ENV` and `MIX_TARGET`, because its own `mix compile` would otherwise
build the shell's env (Mix doesn't export `MIX_ENV` when the env comes from
`preferred_envs`). `mob_app_config.beam` goes to `Mix.Project.compile_path()`. The nx_eigen/fine staging takes a build path,
defaulting to `Mix.Project.build_path()`, so tests pass a fixture path without
changing the working directory.

`ReleaseAndroid.exqlite_ebin!/2` decides what to stage. It returns `:none`
when exqlite is not among the libs the app ships (`HotPush.runtime_lib_names/0`),
so a stale `mix.lock` entry is still skipped. It raises, naming the `.app`
file, when the app ships exqlite but it is not compiled in this env, instead of
building a release without SQLite.

## Consequences

- Dev-only paths (`mix mob.deploy`, simulator and dev device builds) still read
  `_build/dev` where they hard-code it. They run in `dev`, where that equals
  `Mix.Project.build_path()`. Converting them is separate, mechanical work.
- A release under any env other than `dev` needs `mix compile` in that env
  first. The release tasks already compile, so this only matters to someone
  calling the staging functions directly.
