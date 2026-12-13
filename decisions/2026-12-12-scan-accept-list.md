# The security scan has an accept list: one finding, with a reason and a date

- Date: 2026-12-12
- Status: accepted
- Issue: GenericJam/mob_dev#205

## Context

`mix mob.release --security-gate` and `--strict` stop on any critical, high
or medium finding. The only ways past a finding that does not apply to an
app were `--skip <layer>` and leaving the gate off. Both hide every other
finding of that layer, or of the whole scan, including the ones that appear
later.

The case that raised it: five ERTS advisories in the active runtime, fixed
in the next OTP patch release, none reachable in the app (no Erlang
distribution, no XML parsing, a macOS-only path). Skipping `bundled_runtime`
to release would also have hidden its OpenSSL and SQLite findings.

## Decision

`mob.exs` takes an accept list, `config :mob_dev, security_scan: [accept:
[%{id:, reason:, until:}, …]]` (`MobDev.SecurityScan.AcceptList`).

- **The key is nested under `security_scan`.** The list is a scan concern,
  not a release-build one like `exclude_optional_apps`, and the keyword
  leaves room for other scan options. An unknown option under it raises.
- **An entry matches by advisory id**, the `id` the finding already
  carries, optionally narrowed by `package`. `id`, `reason` and `until` are
  required and unknown keys raise: a misspelled `until` must not become an
  entry without a date. A finding with no id cannot be accepted.
- **Accepted findings stay in the report and do not count.** `Finding`
  carries `accepted`, `reason` and `until`; `Report.severity_counts/1` and
  `worst_severity/1` count `Report.open_findings/1` only, so `--strict`, the
  gate and `mob.security_scan.log --strict` agree without each one filtering.
  The terminal and markdown reports list them in a section of their own; the
  JSON keeps them in their layer with the three fields.
- **The history keeps tracking them.** `Report.all_findings/1` still returns
  accepted findings, so `Diff` and the state file see them: an accepted
  finding stays under "Still present", marked `accepted until …`, and moves
  to "Resolved" only when the advisory is gone. Dropping accepted findings
  from the diff would have reported every acceptance as a fix.
- **An expired entry fails.** After its `until` date (the entry holds
  through that day, UTC) it accepts nothing and is itself a `:high` finding
  of the `:accept_list` layer, `MOB-ACCEPT-EXPIRED-<id>`, whether or not the
  advisory is still reported. `until` is required, so no entry outlives its
  date unnoticed. The accept list is applied to the scan's own layers only:
  an entry cannot accept an expiry finding.
- **An unmatched entry is a `⚠` note, not a finding.** The first proposal
  made it a `:high` finding too. A partial scan would then fail on entries
  that are still needed: Linux caches only the Android runtimes, and a layer
  whose tool is missing reports nothing. Telling the two apart needs to know
  which layer an entry belongs to; an optional `layer:` on the entry, turning
  "unmatched while that layer ran" into a failure, was left out and can be
  added later. The gate already prints every `⚠` note of a passing scan.
- **An invalid list raises (`Mix.Error`) before any layer runs.** Layers
  never raise, but this is the project's configuration, not a scan result:
  reading a broken list as empty would block the release on findings the
  project accepted, and reading a broken entry as valid could accept
  something without a date.
- **The list is read from `mob.exs` in the scanned directory**
  (`--project-root`), unlike the strip-set filter of
  `decisions/2026-12-11-scan-reports-what-the-release-ships.md`, which only
  works on the current Mix project: the list needs the file, not a build.
  `MobDev.Config.load_mob_config/1` takes the directory for that.

## Consequences

- A report without an accept list is unchanged: no `:accept_list` layer, the
  same terminal text and markdown. JSON findings gain `accepted: false`,
  `reason: null` and `until: null`.
- With a list, the report has one more layer, `:accept_list`, after the
  scan's own. `--skip accept_list` does nothing: it is not a scan layer.
- Renewing an entry is an edit to `mob.exs`, so it goes through review like
  the rest of the project's configuration. That holds for a list kept in
  `mob.exs` only: `Config` does not merge lists of maps, so an `accept:` in
  an imported, gitignored `mob.local.exs` replaces the committed one. The
  guide says to keep the list in `mob.exs`; the scan does not enforce it.
- An entry accepts every finding with its id. For an advisory that is one
  finding per package. The static-analysis layers (`c_source`,
  `kotlin_source`, `swift_source`) put the rule in `id` and the file in
  `package`, so an entry for a rule also accepts hits written later, until
  its date. The guide warns about it; nothing narrower than `package` exists.
- A `reason`, `id` or `package` holds on one line: the reports print them in
  a table row and in the gate's log.
- The state file does not record that a finding is accepted; the history
  entry of each run says so from that run's report.
