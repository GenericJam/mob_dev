defmodule MobDev.NativeBuildPatchTest do
  # The native build patches app-owned build files that mob_new generated before
  # a fix: header dependency tracking in the iOS build files (MOB-407) and
  # softfp float math for armeabi-v7a C in the Android build.zig (MOB-521).
  # The kernels are pure; the :requires_zig tests build a patched file with the
  # real toolchain and check the behavior the patch is for.
  use ExUnit.Case, async: true

  alias MobDev.NativeBuild

  # The ObjC and Swift compile steps of the iOS templates before MOB-407,
  # verbatim where the patch anchors (the Swift step's glob of mob/ios and the
  # tail of addObjcObject).
  @ios_pre_407 ~S"""
  const std = @import("std");

  pub fn build(b: *std.Build) void {
      const mob_dir = b.option([]const u8, "mob_dir", "") orelse unreachable;
      const sdkroot = b.option([]const u8, "sdkroot", "") orelse unreachable;
      const swift_run = b.addSystemCommand(&.{
          "xcrun",
          "-sdk",
          "iphonesimulator",
          "swiftc",
          "-target",
          "arm64-apple-ios17.0-simulator",
          "-module-name",
          "PatchApp",
          "-import-objc-header",
      });
      swift_run.addArg(b.fmt("{s}/ios/MobDemo-Bridging-Header.h", .{mob_dir}));
      swift_run.addArgs(&.{ "-I", b.fmt("{s}/ios", .{mob_dir}), "-parse-as-library", "-wmo" });
      {
          b.dependOnDirectoryContents(.{ .cwd_relative = b.fmt("{s}/ios", .{mob_dir}) });
          const glob_io = b.graph.io;
          var mob_ios = std.Io.Dir.openDirAbsolute(glob_io, b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true }) catch @panic("mob ios dir not found");
          defer mob_ios.close(glob_io);
          var swift_entries = mob_ios.iterate();
          while (swift_entries.next(glob_io) catch @panic("mob ios dir iterate failed")) |entry| {
              if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".swift")) {
                  swift_run.addFileArg(.{ .cwd_relative = b.fmt("{s}/ios/{s}", .{ mob_dir, entry.name }) });
              }
          }
      }
      swift_run.addArg("-c");
      swift_run.addArg("-emit-objc-header");
      swift_run.addArg("-emit-objc-header-path");
      _ = swift_run.addOutputFileArg("PatchApp-Swift.h");
      swift_run.addArg("-o");
      const swift_obj = swift_run.addOutputFileArg("swift_mob.o");
      b.getInstallStep().dependOn(&b.addInstallFile(swift_obj, "swift_mob.o").step);

      for ([_][]const u8{ "MobNode", "mob_beam" }) |name| {
          const obj = addObjcObject(b, .{
              .name = name,
              .source = b.fmt("{s}/ios/{s}.m", .{ mob_dir, name }),
              .mob_dir = mob_dir,
              .sdkroot = sdkroot,
          });
          b.getInstallStep().dependOn(&b.addInstallFile(obj, b.fmt("{s}.o", .{name})).step);
      }
  }

  const ObjcObjectOptions = struct {
      name: []const u8,
      source: []const u8,
      extra_flags: []const []const u8 = &.{},
      mob_dir: []const u8,
      sdkroot: []const u8,
  };

  fn addObjcObject(b: *std.Build, opts: ObjcObjectOptions) std.Build.LazyPath {
      const run = b.addSystemCommand(&.{
          "xcrun",
          "-sdk",
          "iphonesimulator",
          "cc",
          "-arch",
          "arm64",
          "-mios-simulator-version-min=17.0",
          "-Os",
          "-fobjc-arc",
          "-fmodules",
      });
      run.addArg(b.fmt("-I{s}/ios", .{opts.mob_dir}));
      run.addArg(b.fmt("-isysroot{s}", .{opts.sdkroot}));

      for (opts.extra_flags) |flag| run.addArg(flag);
      run.addArg("-c");
      run.addFileArg(.{ .cwd_relative = opts.source });
      run.addArg("-o");
      return run.addOutputFileArg(b.fmt("{s}.o", .{opts.name}));
  }
  """

  # The Android template's addCObject, unchanged since before MOB-522 (the
  # template's softfp flags live in its flag lists, which the patch doesn't
  # need), driven for one C file on the ABI given by -Dabi.
  @android_pre_522 ~S"""
  const std = @import("std");

  pub fn build(b: *std.Build) void {
      const abi = b.option([]const u8, "abi", "") orelse unreachable;
      const source = b.option([]const u8, "source", "") orelse unreachable;
      const arch: std.Target.Cpu.Arch = if (std.mem.eql(u8, abi, "armeabi-v7a")) .arm else .x86_64;
      const target = b.resolveTargetQuery(.{
          .cpu_arch = arch,
          .os_tag = .linux,
          .os_version_min = .{ .semver = .{ .major = 24, .minor = 0, .patch = 0 } },
          .abi = if (arch == .arm) .androideabi else .android,
      });
      const obj = addCObject(b, .{
          .name = "fp",
          .source = source,
          .target = target,
          .optimize = .ReleaseSmall,
          .c_flags = &.{ "-Os", "-fPIC" },
          .otp_dir = "/nonexistent",
          .erts_vsn = "erts-0",
          .mob_dir = "/nonexistent",
      });
      b.getInstallStep().dependOn(&b.addInstallFile(obj, "fp.o").step);
  }

  const CObjectOptions = struct {
      name: []const u8,
      source: []const u8,
      target: std.Build.ResolvedTarget,
      optimize: std.builtin.OptimizeMode,
      c_flags: []const []const u8,
      otp_dir: []const u8,
      erts_vsn: []const u8,
      mob_dir: []const u8,
  };

  fn addCObject(b: *std.Build, opts: CObjectOptions) std.Build.LazyPath {
      const mod = b.createModule(.{
          .target = opts.target,
          .optimize = opts.optimize,
      });
      mod.addCSourceFile(.{
          .file = .{ .cwd_relative = opts.source },
          .flags = opts.c_flags,
      });
      mod.addIncludePath(.{
          .cwd_relative = b.fmt("{s}/{s}/include", .{ opts.otp_dir, opts.erts_vsn }),
      });
      mod.addIncludePath(.{
          .cwd_relative = b.fmt("{s}/android/jni", .{opts.mob_dir}),
      });

      const obj = b.addObject(.{
          .name = opts.name,
          .root_module = mod,
      });
      return obj.getEmittedBin();
  }
  """

  describe "inject_ios_header_deps/1" do
    test "gives the ObjC compile clang's dependency file, ahead of -c" do
      assert {:patched, out} = NativeBuild.inject_ios_header_deps(@ios_pre_407)

      assert out =~
               ~s|    run.addArgs(&.{ "-MD", "-MF" });\n| <>
                 ~s|    _ = run.addDepFileOutputArg2(b.fmt("{s}.d", .{opts.name}), .{});\n| <>
                 ~s|    run.addArg("-c");\n|
    end

    test "makes the Swift step depend on every mob/ios header its glob sees" do
      assert {:patched, out} = NativeBuild.inject_ios_header_deps(@ios_pre_407)

      assert out =~
               ~r/\} else if \(entry\.kind == \.file and std\.mem\.endsWith\(u8, entry\.name, "\.h"\)\) \{\n(\s*\/\/.*\n)*\s*swift_run\.addFileInput\(\.\{ \.cwd_relative = b\.fmt\("\{s\}\/ios\/\{s\}", \.\{ mob_dir, entry\.name \}\) \}\);\n\s*\}\n/
    end

    test "a patched (or current) build file is left alone" do
      {:patched, out} = NativeBuild.inject_ios_header_deps(@ios_pre_407)
      assert {:already, ^out} = NativeBuild.inject_ios_header_deps(out)
    end

    test "no_match when a step isn't in the template's form, keeping the other's patch" do
      # A Swift step listing its sources (no glob of mob/ios).
      no_glob =
        String.replace(
          @ios_pre_407,
          ~s|b.fmt("{s}/ios/{s}", .{ mob_dir, entry.name })|,
          ~s|b.fmt("{s}/ios/MobText.swift", .{mob_dir})|
        )

      assert {{:no_match, [:swift]}, out} = NativeBuild.inject_ios_header_deps(no_glob)
      assert out =~ ~s|"-MD", "-MF"|
      refute out =~ "addFileInput"

      # The warning names only the step left to port, not the one just patched.
      warning = NativeBuild.ios_header_deps_warning("ios/build.zig", [:swift])
      assert warning =~ "Swift step's mob/ios glob"
      refute warning =~ "-MD -MF"
    end

    # mob_new 0.3.14-0.6.16 globbed through `b.build_root`, which only zig
    # 0.17.0-dev.269 configures, and dev.269 has no addDepFileOutputArg2: the
    # patch would turn the file into one no zig builds.
    test "leaves a build file whose Swift glob uses b.build_root alone" do
      dev269 =
        String.replace(
          @ios_pre_407,
          ~s|std.Io.Dir.openDirAbsolute(glob_io, b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true })|,
          ~s|b.build_root.handle.openDir(b.fmt("{s}/ios", .{mob_dir}), .{ .iterate = true })|
        )

      assert dev269 =~ "b.build_root.handle"
      assert {:build_root, ^dev269} = NativeBuild.inject_ios_header_deps(dev269)
    end
  end

  describe "inject_arm_softfp/1" do
    test "adds -mfloat-abi=softfp to addCObject's flags for arm targets only" do
      assert {:patched, out} = NativeBuild.inject_arm_softfp(@android_pre_522)

      assert out =~
               ~s|.flags = if (opts.target.result.cpu.arch == .arm) | <>
                 ~s|std.mem.concat(b.allocator, []const u8, &.{ opts.c_flags, &.{"-mfloat-abi=softfp"} })|
    end

    test "a build.zig that already passes -mfloat-abi (mob_new >= 0.6.19) is left alone" do
      current = @android_pre_522 <> ~s|\nconst float_abi_flags = &.{"-mfloat-abi=softfp"};\n|
      assert {:already, ^current} = NativeBuild.inject_arm_softfp(current)
    end

    test "no_match when addCObject's flags line isn't recognized" do
      src = String.replace(@android_pre_522, ".flags = opts.c_flags,", ".flags = flags,")
      assert {:no_match, ^src} = NativeBuild.inject_arm_softfp(src)
    end
  end

  describe "patched build files, built" do
    @describetag :requires_zig
    @describetag :tmp_dir
    @describetag timeout: :timer.minutes(5)

    @float_c """
    float fp_f(float a, float b) { return a * b + a / b; }
    double fp_d(double a, double b) { return a * b + a / b; }
    """

    # Soft-float lowering calls these (the AEABI names, or the libgcc ones).
    @soft_float_helpers ~r/__aeabi_[fd](add|sub|mul|div)|__(add|sub|mul|div)[sd]f3/

    test "Android: armeabi-v7a C does float math in VFP; x86_64 builds unchanged", %{tmp_dir: tmp} do
      source = Path.join(tmp, "fp.c")
      File.write!(source, @float_c)
      {:patched, patched} = NativeBuild.inject_arm_softfp(@android_pre_522)

      # Without the patch the object calls the helpers, so the check below isn't vacuous.
      assert Regex.match?(
               @soft_float_helpers,
               build_c(tmp, "old", @android_pre_522, "armeabi-v7a", source)
             )

      obj = build_c(tmp, "patched", patched, "armeabi-v7a", source)
      assert obj =~ "fp_f" and obj =~ "fp_d"
      assert Regex.scan(@soft_float_helpers, obj) == []

      # clang rejects -mfloat-abi for x86_64: the build must not pass it there.
      assert <<0x7F, "ELF", _::binary>> = build_c(tmp, "patched_x86", patched, "x86_64", source)
    end

    @tag :macos_only
    test "iOS: a mob header edit recompiles the ObjC and Swift that read it", %{tmp_dir: tmp} do
      {:patched, patched} = NativeBuild.inject_ios_header_deps(@ios_pre_407)
      mob = Path.join(tmp, "mob")
      ios = Path.join(mob, "ios")
      File.mkdir_p!(ios)

      node_h =
        "#import <Foundation/Foundation.h>\n@interface MobNode : NSObject\n@property int a;\n@end\n"

      File.write!(Path.join(ios, "MobNode.h"), node_h)

      File.write!(
        Path.join(ios, "MobNode.m"),
        ~s(#import "MobNode.h"\n@implementation MobNode\n@end\n)
      )

      File.write!(Path.join(ios, "mob_beam.m"), "int mob_beam_stub(void) { return 0; }\n")
      File.write!(Path.join(ios, "MobDemo-Bridging-Header.h"), ~s(#import "MobNode.h"\n))

      File.write!(
        Path.join(ios, "MobText.swift"),
        "public func mobA(_ n: MobNode) -> Int32 { n.a }\n"
      )

      # Several Swift files, as in mob: swiftc's driver takes another path
      # from three inputs on.
      for n <- 1..3 do
        File.write!(
          Path.join(ios, "MobView#{n}.swift"),
          "public func mobView#{n}() -> Int { #{n} }\n"
        )
      end

      File.write!(Path.join(tmp, "build.zig"), patched)

      first = build_ios(tmp, mob)
      assert first =~ "MobNode.o" and first =~ "mob_beam.o" and first =~ "PatchApp-Swift.h"
      assert build_ios(tmp, mob) == ""

      File.write!(
        Path.join(ios, "MobNode.h"),
        String.replace(node_h, "@end", "@property int b;\n@end")
      )

      edited = build_ios(tmp, mob)
      assert edited =~ "MobNode.o", "MobNode.o was reused after MobNode.h changed"
      assert edited =~ "PatchApp-Swift.h", "swiftc didn't rerun after a bridged header changed"
      refute edited =~ "mob_beam.o"
    end
  end

  # Builds the given build.zig source for `abi` and returns the object's bytes.
  defp build_c(tmp, name, src, abi, source) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "build.zig"), src)
    zig!(dir, ["build", "-Dabi=#{abi}", "-Dsource=#{source}", "--prefix", Path.join(dir, "out")])
    File.read!(Path.join(dir, "out/fp.o"))
  end

  # Runs `zig build` and returns the xcrun steps that ran, one per line, each
  # named by its first output (`run xcrun (MobNode.o) success`; a cached step
  # says `cached`).
  defp build_ios(dir, mob) do
    {sdk, 0} = System.cmd("xcrun", ["--sdk", "iphonesimulator", "--show-sdk-path"])

    dir
    |> zig!([
      "build",
      "--summary",
      "all",
      "-Dmob_dir=#{mob}",
      "-Dsdkroot=#{String.trim(sdk)}",
      "--prefix",
      Path.join(dir, "out")
    ])
    |> then(&Regex.scan(~r/run xcrun \((\S+)\) success/, &1))
    |> Enum.map_join("\n", fn [_, obj] -> obj end)
  end

  defp zig!(dir, args) do
    {out, status} = System.cmd("zig", args, cd: dir, stderr_to_stdout: true)
    assert status == 0, "zig #{Enum.join(args, " ")} failed:\n#{out}"
    out
  end
end
