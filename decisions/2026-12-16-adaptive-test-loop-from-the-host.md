# Foldable and large-screen test loop: AVD presets and host-side controls

- Date: 2026-12-16
- Status: accepted
- Issue: MOB-621 (epic MOB-618)

## Context

From April 2027 Google Play requires "Adaptive ready" (Tier 3) apps: they fill
the window and keep their state across rotation, fold and unfold, window
resizing and multi-window, and take external keyboard and mouse input. Testing
that needed AVDs nobody could create from mob_dev (`mix mob.emulators` said
creating them was out of scope) and a person at the emulator window clicking
its fold and rotate buttons, which an agent can't do and a test can't repeat.

## Decision

**Creating AVDs.** `mix mob.emulators --create PRESET` (`MobDev.Emulators.create_android/2`)
runs avdmanager for five presets: `foldable-1-1` and `foldable-4-3` (the two
emulators Google's T-Config_Orientation names), `pixel-fold`,
`pixel-9-pro-fold` and `medium-tablet`. It downloads nothing: a missing system
image or an unknown device profile stops it with the exact `sdkmanager`
command. Downloads are multi-GB and need licence acceptance, which is the
reason the task used to refuse; naming the command keeps that consent with
the user. It sets `hw.keyboard=yes` (avdmanager writes `no`, Android Studio
`yes`) so the host keyboard reaches the emulator. It verifies the AVD from
`emulator -list-avds` and the config's device and image, not avdmanager's exit
code.

**Controls are a module first.** `MobDev.Adaptive` takes an adb serial and
returns `{:ok, state}` / `{:error, reason}`, so a later `Mob.Test` hook or an
agent calls it directly; `mix mob.adaptive` is a thin shell over it with the
same device selection and lease handling as the other device tasks. The
controls:

| control | mechanism | done when |
|---|---|---|
| fold / unfold / half-open | emulator console `fold`, `unfold`, `posture 2` | device-state committed `CLOSED` / `OPENED` / `HALF_OPENED`, and display 0 has moved screen |
| rotate | `wm user-rotation lock N` / `free` | display 0 reports the rotation and `wm user-rotation` the lock / `free` |
| split / unsplit | WM Shell `splitscreen moveToSideStage` / `exitSplitScreen` (after starting a partner app) | the app's and the partner's tasks are both in split bounds, the app on the requested side / the app's task covers the display |
| resize | `wm size WxH` / `reset` | override reported and display 0's `cur` size matches |
| keyboard | `uinput -` registering a USB keyboard, closing stdin to unplug it | `dumpsys input` lists (or stops listing) it as an external keyboard |

Every control polls one `adb shell` snapshot (device state, `wm size`, `wm
density`, `wm user-rotation`, `dumpsys window displays`, `am stack list`) until
its condition holds **and** WindowManager's view of display 0 has caught up (dp
size consistent with pixel size and density; no visible task reaching past the
display). Each of those extra conditions is there because the first version
returned too early on emulator 36.5: the posture commits about a second before
display 0 moves to the other screen, and after `wm size` the display's `cur`
changes before its configuration and the tasks' bounds do. This is
WindowManager's state, not the app's: nothing here waits for the app to handle
the configuration change or draw its new layout. A test that needs that reads
it from the app (for example over distribution) after the control returns.

The snapshot is strict. Each probe is followed by its own exit status, so a
probe that fails is an error rather than an empty field, and a snapshot missing
any field the readiness checks use (posture, sizes, density, rotation and its
lock, display 0's configuration) is an error. While waiting, a failed snapshot
is retried (the device may be mid-transition) but never counts as done.

`:timeout` bounds the whole call. Every adb call runs in a port with what is
left of the deadline and is killed with its OS process when it runs out, so a
hung adb or device cannot hold a test past its timeout. The runner, the clock
and the sleep are options, which is how the tests drive whole flows
(transitions, timeouts, failed probes, KO replies) against a scripted adb.

A resize that does not take effect puts the previous size back (the previous
override, or none) within the same timeout (the last quarter of it, at most
5 s, is kept for that), and says so; if that fails too, the
error names the `adb … wm size` command that does. `--create` removes an AVD
that avdmanager created but that failed configuration or verification (or
names the `avdmanager delete avd` command), so a retry is not refused as
"already exists". `mix mob.emulators` parses strictly: unknown options, bad
values (`--api banana`), stray arguments, two actions, and `--name`/`--api`/
`--tag` without `--create` are errors.

Rotation uses `wm user-rotation` rather than the console's `rotate` (a
relative quarter turn of the virtual sensor): it is absolute, idempotent and
works on physical devices too. `adb emu` exits 0 when the console answers
`KO:`, so console replies are parsed. `dumpsys window displays` is read for
display 0 by id, because on API 36 a foldable's second display can be listed
first.

## Consequences

- **The generic foldable profiles cannot fold on today's images.** The API 36
  (r7), 36.1 (r4) and 37.0 (r8) google_apis images and emulators 36.5.10 to
  37.4.4 ship device-state configuration (`data/misc/<device>/`) only for `pixel_fold`,
  `pixel_9_pro_fold` and `pixel_10_pro_fold`. `foldable_1_1` and `foldable_4_3`
  boot with their inner display (2106x2106 and 2688x2016) and a single
  `DEFAULT` device state; `fold` then fails with a message saying so. Copying
  the Pixel files into the AVD does not help: the files only enter userdata
  when it is created, and the API 36 r7 guest has no `com.android.internal.emulation.<device>` framework overlay for those names (the Pixel foldables have one).
  `--create` warns when the image has no configuration for the profile.
  The 1:1 and 4:3 presets still serve the inner-display checks (letterboxing,
  multi-window, resize); fold tests use `pixel-fold` or `pixel-9-pro-fold`.
- **`resize` is the whole display, not a freeform window.** It produces the
  configuration change of a window resize (and crosses `sw600dp` on demand),
  which is what T-Config_State needs; desktop windowing is not covered.
- **Split screen needs the WM Shell's dumpsys command interface**, which is
  internal to SystemUI and may change between releases; the effect check
  turns a silent change into an error.
- **Rotation locks and size overrides persist on the device.** The task only
  acts on a physical device when it is named with `--device`.
- **API 37.** The fixtures cover API 35, 36 and 37.0 (emulator 37.3.10).
  *Corrected 2026-12-17: an earlier revision of this record said there was no
  API 37 fixture because the 37.0 image needs emulator 37.x; the image and
  emulator were then installed and the fixture captured.*
- **cmdline-tools 24 or newer** is needed for `foldable_1_1` and
  `foldable_4_3`; older tools get the `sdkmanager "cmdline-tools;latest"` hint.
