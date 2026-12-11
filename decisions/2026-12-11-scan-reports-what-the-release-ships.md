# The security scan reports OTP advisories only for what the release ships

- Date: 2026-12-11
- Status: accepted

## Context

The `bundled_runtime` layer matches erlang/otp advisories against the
`lib/<app>-<vsn>` directories of the cached runtime tarball
(`decisions/2026-10-22-bundled-runtime-upstream-advisories.md`). A release
does not ship that tree whole: both slim passes strip OTP libs no Mob app
uses (`snmp`, `inets`, `xmerl`, `megaco`…) unless the app needs them. An
app was therefore flagged for advisories in libs its release leaves out,
and `mix mob.release --security-gate` blocked on them.

Three places held a strip list, and they had already drifted:

- `MobDev.OtpAssetBundle` (Android release, `otp.zip`);
- the bash loop of the generated `release_device.sh` (iOS release), which
  adds `common_test mnesia eldap odbc ssh` and skipped the names release.ex
  passed in `MOB_SLIM_KEEP_LIBS`;
- `MobDev.OtpAudit.Slim` (`mix mob.deploy --slim`, development builds),
  which adds `compiler` too.

A scanner with a fourth copy would drift as well, and a list that strips
less than the release only costs a false finding, while one that strips
more hides a shipped vulnerability.

## Decision

`MobDev.OtpReleaseLibs` answers "which OTP libs does a release keep" per
platform (`:android`, `:ios`): the default lists, the app's required
closure (`required/4`), and the strip set (`strip_set/3`: the default, minus
the required closure, plus `:strip_extra_prefixes`, minus
`:keep_prefixes`). `OtpAssetBundle`, `ReleaseAndroid`'s staged closure, the
iOS release and the scan call it.

- **The iOS script carries no list.** release.ex computes the strip set and
  passes it in `MOB_SLIM_STRIP_LIBS`; the loop strips those names. Keeping
  the list in bash and only interpolating it would have left the precedence
  rules in two languages.
- **The scan computes the strip set as `mix mob.release` would, now**
  (`release_stripped/3`): the project's runtime dependency set from the
  current Mix env's build (`HotPush.runtime_lib_names/1`, `:android_release`
  or `:ios_release`), the closure through the tarball's own `.app` files, and
  mob.exs (`exclude_optional_apps`, `android_strip_extra_prefixes`). An
  `otp/<lib>` finding for a stripped lib becomes a note, per tarball, before
  the platforms are merged: an advisory stays a finding while any platform
  ships the lib.
- **When the project is not compiled for the current env, nothing is
  filtered.** The dependency set would be incomplete and a lib the release
  keeps (`inets` for a dep that needs it) would read as stripped. The layer
  says so in a `⚠` note. An invalid `android_strip_extra_prefixes` is the
  same: a note, no filtering, no raise.
- **Both iOS runtimes are the iOS release's.** The simulator runtime is
  never released; counting it as unslimmed would keep every stripped-lib
  advisory as a finding on any machine with a simulator cache.
- **`OtpAudit.Slim` keeps its own baseline.** It slims development
  deploys, not releases (its baseline also strips `compiler`, which both
  releases keep, `decisions/2026-05-25-keep-compiler-in-slim-strip.md`),
  and the scan does not describe those builds.

## Consequences

- A `--no-slim` release ships every lib; the scan cannot know the flag, so
  its notes for stripped libs understate that build. The summary note says
  so.
- An OTP lib named in `exclude_optional_apps` and outside the closure is
  also pruned from the Android staging tree by
  `ReleaseAndroid.prune_staged_apps!/3`; the scan does not count that, so
  such a lib's advisories stay findings (the safe direction).
- ERTS and OpenSSL always ship and are unaffected.
