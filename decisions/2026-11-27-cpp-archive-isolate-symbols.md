# cpp_archive: `isolate_symbols`, one global per NIF archive

- Date: 2026-11-27
- Status: accepted
- Issue: webrtc-a9t.6 (mob_webrtc beads); spike in
  `mob/decisions/2026-11-27-webrtc-engine-split.md` ("Spike results")

## Context

Every cpp_archive NIF is static-linked into one app binary. `ex_dtls` and
`ex_libsrtp` both carry unifex's generated C runtime, so they define the same
globals (`unifex_*` helpers, `STATE_RESOURCE_TYPE`). Linked side by side they
fail with duplicate symbols, or, where the linker picks one copy, one NIF
silently uses the other's resource type. The spike fixed this by hand in a
shell script; a plugin needs the build to do it.

## Decision

A cpp_archive entry may set `isolate_symbols: true`. After compiling, the
objects are prelinked into one relocatable object whose only global definition
is `:nm_symbol` (plus, on iOS, any Objective-C class; see below), and
`lib<module>.a` holds that one object:

- iOS: `ld -r -arch arm64 -platform_version <ios|ios-simulator> 17.0 17.0
  -exported_symbol '_OBJC_CLASS_$_*' -exported_symbol '_OBJC_METACLASS_$_*'
  -exported_symbol _<sym>`. Apple's new linker has no `-d`.
- Android: `ld.lld -r`, then `llvm-objcopy --keep-global-symbol=<sym>`.

Undefined references stay undefined. `:prebuilt` archives are not folded in:
they keep linking beside the archive, as before.

The build then lists the prelinked object's symbols with `nm` and fails, naming
them, if `:nm_symbol` isn't a global `T`, if any other symbol (ObjC classes
aside) is a global definition, or if **any** common symbol remains, global or
local.

## Why Objective-C classes stay global

The ObjC runtime registers classes from `__objc_classlist` by name, not through
the linker's symbols. Hiding `_OBJC_CLASS_$_X` only hides the clash: two
isolated NIFs defining `@implementation SameName` linked without error, the
runtime logged "Class SameName is implemented in both", and both NIFs ran the
first one's methods (found in pre-commit review). Exported, the same pair fails
the link with `duplicate symbol '_OBJC_METACLASS_$_SameName'`, the same as
without isolation. Isolation can't separate ObjC classes, so it leaves them
alone. Android has no ObjC, so its command is unchanged.

## Why a hidden init is caught here

`ERL_NIF_INIT` sets no visibility, so a NIF compiled with `-fvisibility=hidden`
gets a hidden init. Without isolation that still links. Apple `ld -r
-exported_symbol` turns it local ("was a private external"), and the archive
check would then report that the sources never emitted it. The prelink check
requires a global `T` and names `__attribute__((visibility("default")))`.

## Why commons are an error on both platforms

A tentative C definition (`int x;`) is a common symbol when compiled with
`-fcommon`, which Apple clang still does by default for C.

- Apple `ld -r` leaves a common global even with `-exported_symbol`, so two
  NIFs would share it.
- On ELF, `ld.lld -r` keeps it common and `llvm-objcopy --keep-global-symbol`
  makes it a *local* common. The final `ld.lld` link then gives it no storage:
  it became an `ABS` symbol at address 4 (its alignment) in a test link with
  NDK 27.2, while the other NIF's copy got real storage. No warning. Code
  reading it would read address 4.

Checking only global definitions (`nm -g -U` / `llvm-nm -g --defined-only`)
misses the ELF case, so the check reads the full `nm` listing and treats `C`
of any binding as a leftover. The fix in the message is `-fno-common` (or
renaming the symbol per NIF, which is what the spike did for
`STATE_RESOURCE_TYPE`).

The builder does not force `-fno-common` itself: it forces only `-fPIC` and
leaves the rest of the flags to the plugin (see the CppArchive moduledoc).

## Consequences

- A non-boolean `:isolate_symbols` is rejected by `mix mob.validate_plugin`
  and again by `CppArchive.build/3`, since a host build doesn't validate the
  manifest; reading it as false would hand back an unisolated archive.
- Verified on the host: ios_sim through `build/3` in ExUnit with the real
  Xcode toolchain; android_arm64/arm32/x86_64 through `build/3` by hand with
  NDK 27.2 (link of two isolated archives, the `-fcommon` failure); the
  ios_device `ld -r` command by hand. Not yet linked into an app on a device.
