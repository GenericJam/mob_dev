# Testing on foldables and large screens

From April 2027 Google Play expects apps to be
[Adaptive ready (Tier 3)](https://developer.android.com/docs/quality-guidelines/adaptive-app-quality/tier-3):
they fill the window, keep their state across rotation, fold and unfold and
window resizing, work in split screen, and take external keyboard and mouse
input. mob_dev creates the emulators Google's tests name and drives those
changes from the host, so you, a test or an agent can run the checks without
clicking the emulator's toolbar.

## 1. Create the emulators

```bash
mix mob.emulators --presets
mix mob.emulators --create foldable-1-1     # Foldable (1:1 inner display)
mix mob.emulators --create foldable-4-3     # Foldable (4:3 inner display)
mix mob.emulators --create pixel-fold       # folds: use for fold / unfold
mix mob.emulators --create medium-tablet
mix mob.emulators --start --id Mob_Pixel_Fold_API_36
```

The system image must be installed (default `system-images;android-36;google_apis;<host abi>`,
`--api` to change it). mob_dev downloads nothing; when the image or the device
profile is missing it prints the `sdkmanager` command to run. The generic
foldable profiles need command-line tools 24 or newer.

**Only the Pixel foldables fold.** The current system images ship the
device-state configuration that makes an emulator fold for `pixel_fold`,
`pixel_9_pro_fold` and `pixel_10_pro_fold` only. `foldable-1-1` and
`foldable-4-3` boot with their inner display and cannot fold; use them for the
1:1 and 4:3 checks (letterboxing, split screen, resizing) and `pixel-fold` or
`pixel-9-pro-fold` for fold and unfold. `--create` warns when this applies.

## 2. Drive the changes

The device must run Android 12 (API 31) or newer.

```bash
mix mob.adaptive state                 # posture, rotation, size, dp, visible tasks
mix mob.adaptive fold                  # unfold, half-open
mix mob.adaptive rotate 90             # 0, 90, 180, 270, auto
mix mob.adaptive split                 # your app next to Settings
mix mob.adaptive resize 600dp          # or 1200x1800, or reset
mix mob.adaptive unsplit
mix mob.adaptive keyboard              # plug in a USB keyboard until Enter
```

Each command waits until WindowManager shows the change (the posture, the
display's rotation, rotation lock, size and configuration, your app's task
bounds, the keyboard in the input service) and fails with what the device
reports if it does not, within `--timeout` milliseconds, adb included. That is
the system's side: your app may still be handling the change when the command
returns, so check your app's own state after it. Pick the
device with `--device`; without it the one connected emulator is used.

From Elixir, the same controls are `MobDev.Adaptive`:

```elixir
{:ok, state} = MobDev.Adaptive.fold("emulator-5554")
state.posture        #=> :closed
state.screen_dp      #=> %{sw: 411, w: 411, h: 797}
{:ok, _} = MobDev.Adaptive.split("emulator-5554", "com.example.my_app")
{:ok, kb} = MobDev.Adaptive.attach_keyboard("emulator-5554")
:ok = MobDev.Adaptive.detach_keyboard(kb)
```

Undo what you changed: `rotate auto` and `resize reset`. Size overrides
survive a reboot.

## 3. What to check

The Tier 3 tests, and the mob_dev command for each change they ask for:

| Test | Do | Check |
|---|---|---|
| T-Config_Orientation | `rotate`, `fold`/`unfold`/`half-open`, `split`, `resize` | The app fills its window (`state` shows its task bounds); `adb shell dumpsys activity activities` says `areBoundsLetterboxed=false` for your activity |
| T-Config_State | Scroll, type, start playback; then each change above | Scroll position, typed text, focus and keyboard, playback position are kept |
| T-Config_Combinations | Chains: `split`, `rotate 90`, `fold`, `resize 400dp`, … | Nothing crashes; layout follows |
| T-Multi-Window_Functionality | `split`, then rotate, fold and resize in split | The app works in each window size |
| T-Multi-Window_Focus | Start something that updates, `split`, tap the other app | Your app keeps updating while unfocused |
| T-Keyboard_Input | `keyboard`, type with `adb shell input keyboard text …`, Enter to unplug | Typing works with and without it; no relaunch |
| T-Mouse_Trackpad_Basic | `adb shell input mouse tap X Y`, `input mouse scroll X Y --axis VSCROLL,-5` (or `HSCROLL`) | Clicks, selection and scrolling work |

A configuration change that relaunches the activity shows in logcat as
`finishDrawing of relaunch` for your activity's window.
