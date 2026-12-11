# Android otp.zip: strip every BEAM to the device runtime's chunks, fail on error

- Date: 2026-12-01
- Status: accepted
- Issue: GenericJam/mob_dev#166 (split out of it)

## Context

`MobDev.OtpAssetBundle` builds the `otp.zip` that an Android release AAB
carries. On one app it came out at 40 MB, barely smaller than the unslimmed
tree. Three things made the slim pass a near no-op:

- mob's OTP tarballs are built on macOS and carry AppleDouble files (`._<name>`,
  resource forks), next to almost every file: 937 `._*.beam` alone.
- The BEAM pass ran `beam_lib:strip_release/1` under a `catch` that ignored
  the result. It stopped at the first `._*.beam`, which is not a BEAM, so no
  BEAM lost its `Dbgi`/`Docs` chunks, and nothing reported it.
- `strip_release/1` walks `lib/*/ebin` and never saw the app's own
  flat `<app>/` directory.

The runtime also carried its own `lib/exqlite-0.36.0`, which shipped next to
the app's exqlite.

## Decision

- Delete `._*` files first.
- Strip every `.beam` of the staging tree one file at a time, and return an
  error naming the files that fail. A build that cannot strip is a build that
  silently ships debug info, so it stops. Rebuild each module with the explicit
  OTP 29 runtime chunk set (`Atom AtU8 Attr Code StrT ImpT ExpT FunT LitT Line
  Type Meta Recs DbgB`). `Mix.Release.strip_beam/2` cannot enforce that exact
  set: its `:keep` option adds to the build host's significant chunks.
- Remove `erts-*/{doc,man,src,include}`, `lib/*/doc` and `usr/include` with
  the `lib/*/{src,include}` already removed. A running BEAM never reads them.
- `ReleaseAndroid` removes the runtime's `lib/exqlite-*` before staging the
  app's, as `mix mob.deploy` already prunes on the device.
- `android_strip_extra_prefixes` in `mob.exs` reaches
  `OtpAssetBundle.build/3`'s existing `:strip_extra_prefixes`. It is explicit,
  so it wins over the app's dependency closure.
- `build/3` removes its staging directory in an `after`, so a failed or
  raising step does not leave a copy of the runtime in the temp dir. Failed
  `find` calls return an error tuple.

## Consequences

- On one app: `otp.zip` 40.0 MB → 11.4 MB, AAB 88.1 MB → 59.9 MB.
- Release builds retain the `Line` chunk used for stack-trace locations, but
  lose the full `Dbgi` debugging metadata as they would from
  `mix release --strip-beams`. Docs (`h/1`, `Code.fetch_docs/1`) are gone on
  the device.
- A lib named in `android_strip_extra_prefixes` that the app does load
  crashes it at runtime. Nothing checks this at build time.
- The host's OTP rewrites BEAMs built by the runtime's OTP, but the retained
  chunks are chosen for the device runtime rather than inherited from the
  host.
- The iOS release keeps its own strip pass in `release_device.sh`.

Correction recorded 2026-12-01: the original decision used
`Mix.Release.strip_beam/2` and claimed host/runtime major-version parity made
the result stable. That helper retains the host's
`:beam_lib.significant_chunks/0`, whose documented set may change, so the
Android result still depended on the host. The original Consequences section
also stated that stack traces lose line-level debug info; `Line` is retained
and `Dbgi` is what is dropped. The text above replaces both claims.

Update 2026-12-11: the iOS release still slims in `release_device.sh`, but
the names it strips now come from `MobDev.OtpReleaseLibs`, as Android's do
(`decisions/2026-12-11-scan-reports-what-the-release-ships.md`).
