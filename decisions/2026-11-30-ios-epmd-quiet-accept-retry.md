# iOS device EPMD: quiet retry on transient accept errors, patched at build time

- Date: 2026-11-30
- Status: accepted
- Issue: GenericJam/mob#215, MOB-580

## Context

iOS device dev builds run OTP's EPMD as a thread in the app. After a screen
lock of about 3 s or more, its listening socket keeps selecting readable while
`accept()` fails with EAGAIN. Stock `do_accept` (`erts/epmd/src/epmd_srv.c`)
calls `dbg_perror(g, "error in accept")` before `switch (errno)`:

- `otp-5c9c69fc`: `dbg_perror` doesn't preserve `errno`, so the switch falls
  to `default:` and `epmd_cleanup_exit(g, 1)` exits the whole app.
- `otp-d199a49a` (OTP 29.1.2): `dbg_perror` preserves `errno` and EAGAIN
  returns, but the select loop retries at once and logs every time:
  ~15 MB/s into `Documents/beam_stdout.log`, 2.37 GB in one report, until the
  phone had no storage left.

## Decision

`NativeBuild.patch_epmd_source/1`, which already guarded `run_daemon`, also
rewrites `do_accept`'s error block before the device build compiles it: save
`errno` first; on the transient errors (EAGAIN, EWOULDBLOCK where it differs,
ECONNABORTED, EINTR, plus whatever else the source lists, EMFILE/ENFILE on
OTP 29.1.2) sleep 200 ms and return without logging; restore `errno`, log and
exit only on the default branch. It applies to any OTP tree with the stock
block (the cache or `ios_epmd_build_src`), detects its own marker comment to
stay idempotent, and fails the build if the block has another shape.

At build time, not in the OTP tarball (`scripts/release/patches/`): patching
at build time fixes the trees users already have cached, with no new runtime
hash to publish and download. The sleep bounds the spin to about five
wake-ups per second per dead listener; it doesn't recreate EPMD's sockets.

## Consequences

- The app survives the lock and stops writing, but EPMD (4369) and the node's
  distribution port stay unreachable afterwards: `mix mob.deploy` restarts the
  app instead of hot-loading, and `mix mob.connect` reconnects. Recreating the
  listeners and restarting distribution on resume (prototyped in the issue) is
  separate work.
- While EPMD's listeners are dead, its loop sleeps 200 ms per failing
  listener, so it answers its live connections that much slower.
- A future OTP whose `do_accept` changes shape stops the iOS device build with
  "epmd_srv.c patch pattern did not match"; update the pattern in
  `patch_epmd_accept/1` and its fixtures in `native_build_test.exs`.
- GenericJam/mob#265 caps `beam_stdout.log` on iOS on the mob side, so
  another runaway writer can't fill the phone either (unreleased when this
  was written: mob after 0.9.35).
