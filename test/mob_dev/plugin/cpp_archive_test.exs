defmodule MobDev.Plugin.CppArchiveTest do
  use ExUnit.Case, async: false

  import Mox

  alias MobDev.Plugin.CppArchive

  setup :verify_on_exit!

  setup do
    Application.put_env(:mob_dev, :release_shell, MobDev.Release.ShellMock)
    on_exit(fn -> Application.delete_env(:mob_dev, :release_shell) end)
    :ok
  end

  defp spec(extra \\ %{}) do
    Map.merge(
      %{
        module: :nx_eigen_nif,
        sources: ["/plug/c_src/nx_eigen_nif.cpp", "/plug/c_src/fft.cpp"],
        includes: ["/plug/c_src"],
        cxxflags: ["-std=c++17", "-DSTATIC_ERLANG_NIF_LIBNAME=nx_eigen"],
        cxxflags_android: ["-mbranch-protection=standard"],
        cxxflags_ios: [],
        nm_symbol: "nx_eigen_nif_init"
      },
      extra
    )
  end

  # ── Pure surface ──────────────────────────────────────────────────────

  describe "cxxflags/3" do
    test "forces -fPIC first, then base, then android flags, then -I includes" do
      flags = CppArchive.cxxflags(spec(), :android_arm64, ["/inc/a", "/inc/b"])

      assert hd(flags) == "-fPIC"
      assert "-std=c++17" in flags
      assert "-DSTATIC_ERLANG_NIF_LIBNAME=nx_eigen" in flags
      assert "-mbranch-protection=standard" in flags
      assert "-I/inc/a" in flags
      assert "-I/inc/b" in flags
    end

    test "uses cxxflags_ios (not android) on an iOS target" do
      s = spec(%{cxxflags_android: ["-android-only"], cxxflags_ios: ["-ios-only"]})
      flags = CppArchive.cxxflags(s, :ios_device, [])

      assert "-ios-only" in flags
      refute "-android-only" in flags
    end

    test "preserves include order" do
      flags = CppArchive.cxxflags(spec(), :ios_sim, ["/first", "/second", "/third"])
      includes = Enum.filter(flags, &String.starts_with?(&1, "-I"))
      assert includes == ["-I/first", "-I/second", "-I/third"]
    end

    test "android_arm32 gets the armv7 ABI flags; arm64 does not" do
      arm32 = CppArchive.cxxflags(spec(), :android_arm32, [])
      arm64 = CppArchive.cxxflags(spec(), :android_arm64, [])

      assert "-march=armv7-a" in arm32
      assert "-mfloat-abi=softfp" in arm32
      assert "-mthumb" in arm32

      refute "-march=armv7-a" in arm64
    end

    test "x86_64 drops Arm-only hardening; Arm targets keep it" do
      x86 = CppArchive.cxxflags(spec(), :android_x86_64, [])
      refute Enum.any?(x86, &String.starts_with?(&1, "-mbranch-protection"))
      assert "-std=c++17" in x86

      assert "-mbranch-protection=standard" in CppArchive.cxxflags(spec(), :android_arm64, [])

      c =
        CppArchive.cflags(
          spec(%{cflags_android: ["-mbranch-protection=standard"]}),
          :android_x86_64,
          []
        )

      refute "-mbranch-protection=standard" in c
    end
  end

  describe "cflags/3" do
    test "takes :cflags + the platform's cflags, never the C++ flags" do
      s =
        spec(%{
          cflags: ["-std=c11", "-O3"],
          cflags_android: ["-android-c"],
          cflags_ios: ["-ios-c"]
        })

      flags = CppArchive.cflags(s, :android_arm64, ["/inc"])

      assert hd(flags) == "-fPIC"
      assert "-std=c11" in flags
      assert "-android-c" in flags
      assert "-I/inc" in flags
      refute "-std=c++17" in flags
      refute "-mbranch-protection=standard" in flags
      refute "-ios-c" in flags

      assert "-ios-c" in CppArchive.cflags(s, :ios_sim, [])
    end

    test "android_arm32 C objects get the armv7 ABI flags too" do
      assert "-mfloat-abi=softfp" in CppArchive.cflags(spec(), :android_arm32, [])
    end
  end

  describe "object_name/1" do
    test "same basename in different directories gives different objects" do
      a = CppArchive.object_name("/p/ggml-cpu/quants.c")
      b = CppArchive.object_name("/p/ggml-cpu/arch/arm/quants.c")

      assert a =~ ~r/^quants-[0-9a-f]{8}\.o$/
      assert b =~ ~r/^quants-[0-9a-f]{8}\.o$/
      refute a == b
      assert a == CppArchive.object_name("/p/ggml-cpu/quants.c")
    end
  end

  describe "resolve_deps/2" do
    test "resolves {:dep, name, sub} tokens against deps_path, passes strings through" do
      entries = ["/plug/c_src", {:dep, :nx_eigen, "eigen-3.4.0"}, {:dep, :fine, "c_include"}]

      assert CppArchive.resolve_deps(entries, "/proj/deps") == [
               "/plug/c_src",
               "/proj/deps/nx_eigen/eigen-3.4.0",
               "/proj/deps/fine/c_include"
             ]
    end

    test "resolves a dep-sourced .cpp path (NxEigen's NIF lives in the nx_eigen dep)" do
      assert CppArchive.resolve_deps([{:dep, :nx_eigen, "c_src/nx_eigen_nif.cpp"}], "/d") ==
               ["/d/nx_eigen/c_src/nx_eigen_nif.cpp"]
    end
  end

  describe "archive_name/1" do
    test "is lib<module>.a" do
      assert CppArchive.archive_name(:nx_eigen_nif) == "libnx_eigen_nif.a"
    end
  end

  describe "check_symbol_present/3" do
    test ":ok when the T symbol is present" do
      assert CppArchive.check_symbol_present(
               "0000000000000000 T nx_eigen_nif_init\n",
               "nx_eigen_nif_init",
               "/x/lib.a"
             ) == :ok
    end

    test "precondition_failed when missing" do
      assert {:error, {:precondition_failed, msg}} =
               CppArchive.check_symbol_present("0000 t other\n", "nx_eigen_nif_init", "/x/lib.a")

      assert msg =~ "nx_eigen_nif_init"
    end
  end

  describe "prelink_commands/5" do
    test "iOS simulator: one ld -r exporting ObjC classes and the underscored init symbol" do
      assert [argv] =
               CppArchive.prelink_commands(:ios_sim, "x_nif_init", ["/o/a.o", "/o/b.o"], "/o/x.o")

      assert argv ==
               ["xcrun", "-sdk", "iphonesimulator", "ld", "-r", "-arch", "arm64"] ++
                 ["-platform_version", "ios-simulator", "17.0", "17.0"] ++
                 ["-exported_symbol", "_OBJC_CLASS_$_*"] ++
                 ["-exported_symbol", "_OBJC_METACLASS_$_*"] ++
                 ["-exported_symbol", "_x_nif_init", "-o", "/o/x.o", "/o/a.o", "/o/b.o"]
    end

    test "iOS device: the iphoneos SDK and the ios platform" do
      assert [["xcrun", "-sdk", "iphoneos", "ld" | rest]] =
               CppArchive.prelink_commands(:ios_device, "x_nif_init", ["/o/a.o"], "/o/x.o")

      assert ["-platform_version", "ios", "17.0", "17.0"] ==
               Enum.slice(rest, 3, 4)
    end

    test "Android: ld.lld -r, then llvm-objcopy keeps only the (unprefixed) symbol global" do
      bin = "/ndk/toolchains/llvm/prebuilt/#{MobDev.NdkVersion.host()}/bin"

      for target <- [:android_arm64, :android_arm32, :android_x86_64] do
        assert CppArchive.prelink_commands(
                 target,
                 "x_nif_init",
                 ["/o/a.o", "/o/b.o"],
                 "/o/x.o",
                 ndk_root: "/ndk"
               ) == [
                 ["#{bin}/ld.lld", "-r", "-o", "/o/x.o", "/o/a.o", "/o/b.o"],
                 ["#{bin}/llvm-objcopy", "--keep-global-symbol=x_nif_init", "/o/x.o"]
               ]
      end
    end
  end

  describe "check_isolated/3" do
    test ":ok when the init symbol is the only global definition (Mach-O nm output)" do
      nm = """
      0000000000000008 T _x_nif_init
      0000000000000000 t _helper
      0000000000000028 s _shared_state
      0000000000000000 t ltmp0
                       U _enif_make_atom
      """

      assert CppArchive.check_isolated(nm, "_x_nif_init", "/o/x.o") == :ok
    end

    test ":ok on llvm-nm output with undefined and local symbols" do
      nm = """
      0000000000000000 t $x
      0000000000000008 T x_nif_init
      0000000000000000 t helper
                       U enif_make_atom
                       w __cxa_finalize
      """

      assert CppArchive.check_isolated(nm, "x_nif_init", "/o/x.o") == :ok
    end

    test "names a global definition the prelink left behind" do
      nm = "0000000000000008 T x_nif_init\n0000000000000010 T extra_api\n"

      assert {:error, {:precondition_failed, msg}} =
               CppArchive.check_isolated(nm, "x_nif_init", "/o/x.o")

      assert msg =~ "T extra_api"
      assert msg =~ "/o/x.o"
    end

    test "a common symbol fails, global (Apple ld -r) or local (llvm-objcopy), naming the fix" do
      apple = "0000000000000008 T _x_nif_init\n0000000000000004 C _shared_state\n"
      # llvm-nm prints a local common (what --keep-global-symbol makes of one) as C too
      elf = "0000000000000008 T x_nif_init\n0000000000000004 C shared_state\n"

      for {nm, sym} <- [{apple, "_x_nif_init"}, {elf, "x_nif_init"}] do
        assert {:error, {:precondition_failed, msg}} = CppArchive.check_isolated(nm, sym, "/o")
        assert msg =~ "shared_state"
        assert msg =~ "-fno-common"
        assert msg =~ "rename the symbol per NIF"
      end
    end

    test "ObjC class symbols may stay global; other ObjC data may not" do
      nm = """
      0000000000000168 S _OBJC_CLASS_$_SameName
      0000000000000140 S _OBJC_METACLASS_$_SameName
      0000000000000020 T _x_nif_init
      0000000000000000 t -[SameName v]
                       U _OBJC_CLASS_$_NSObject
      """

      assert CppArchive.check_isolated(nm, "_x_nif_init", "/o") == :ok

      assert {:error, {:precondition_failed, msg}} =
               CppArchive.check_isolated(
                 nm <> "0000000000000180 S _OBJC_IVAR_$_SameName.x\n",
                 "_x_nif_init",
                 "/o"
               )

      assert msg =~ "S _OBJC_IVAR_$_SameName.x"
    end

    test "a symbol name with spaces is still classified (Mach-O indirect)" do
      nm =
        "0000000000000008 T _x_nif_init\n0000000000000010 I _alias (indirect for _x_nif_init)\n"

      assert {:error, {:precondition_failed, msg}} =
               CppArchive.check_isolated(nm, "_x_nif_init", "/o")

      assert msg =~ "I _alias (indirect for _x_nif_init)"
    end

    test "an init the prelink made local (-fvisibility=hidden) fails, naming the fix" do
      for nm <- ["0000000000000008 t _x_nif_init\n", "0000000000000008 t _helper\n"] do
        assert {:error, {:precondition_failed, msg}} =
                 CppArchive.check_isolated(nm, "_x_nif_init", "/o")

        assert msg =~ "T _x_nif_init"
        assert msg =~ ~s|visibility("default")|
      end
    end
  end

  # ── build/3 option + spec validation ──────────────────────────────────

  describe "build/3 — required options/fields" do
    test "missing :out_dir is a precondition_failed" do
      assert {:error, {:precondition_failed, msg}} = CppArchive.build(spec(), :ios_device, [])
      assert msg =~ ":out_dir"
    end

    test "missing :erts_include is a precondition_failed" do
      assert {:error, {:precondition_failed, msg}} =
               CppArchive.build(spec(), :ios_device, out_dir: "/o")

      assert msg =~ ":erts_include"
    end

    test "missing :nm_symbol in spec is a precondition_failed" do
      s = Map.delete(spec(), :nm_symbol)

      assert {:error, {:precondition_failed, msg}} =
               CppArchive.build(s, :ios_device, out_dir: "/o", erts_include: "/e")

      assert msg =~ ":nm_symbol"
    end

    test "a non-boolean :isolate_symbols is a precondition_failed, not a silent skip" do
      s = Map.put(spec(), :isolate_symbols, "yes")

      assert {:error, {:precondition_failed, msg}} =
               CppArchive.build(s, :ios_device, out_dir: "/o", erts_include: "/e")

      assert msg =~ ":isolate_symbols"
    end
  end

  # ── build/3 full sequence ─────────────────────────────────────────────

  describe "build/3 — ios_device full sequence" do
    test "xcrun clang++ compile per source, archive, verify Mach-O (underscored) symbol" do
      Mox.stub(MobDev.Release.ShellMock, :file?, fn _ -> true end)
      Mox.expect(MobDev.Release.ShellMock, :mkdir_p, 2, fn _ -> :ok end)

      # one compile per source (2)
      Mox.expect(MobDev.Release.ShellMock, :cmd, 2, fn argv, _ ->
        assert Enum.take(argv, 4) == ["xcrun", "-sdk", "iphoneos", "clang++"]
        assert "-fPIC" in argv
        assert "-c" in argv
        assert "-std=c++17" in argv
        {:ok, ""}
      end)

      Mox.expect(MobDev.Release.ShellMock, :rm_f, fn _ -> :ok end)
      # ar
      Mox.expect(MobDev.Release.ShellMock, :cmd, fn argv, _ ->
        assert "rcs" in argv
        {:ok, ""}
      end)

      # ranlib
      Mox.expect(MobDev.Release.ShellMock, :cmd, fn _argv, _ -> {:ok, ""} end)
      # nm — Mach-O underscored symbol
      Mox.expect(MobDev.Release.ShellMock, :cmd, fn argv, _ ->
        assert List.last(argv) =~ "libnx_eigen_nif.a"
        {:ok, "0000000000000000 T _nx_eigen_nif_init\n"}
      end)

      assert {:ok, info} =
               CppArchive.build(spec(), :ios_device,
                 out_dir: "/fake/out",
                 erts_include: "/fake/erts/include",
                 deps_path: "/fake/deps"
               )

      assert info.module == :nx_eigen_nif
      assert info.archive == "/fake/out/libnx_eigen_nif.a"
      assert [_, _] = info.objects
    end

    test "a .c source compiles with clang and CFLAGS; same-named sources keep separate objects" do
      s =
        spec(%{
          sources: ["/p/ggml.c", "/p/cpu/quants.c", "/p/cpu/arm/quants.c", "/p/whisper.cpp"],
          cflags: ["-std=c11"]
        })

      Mox.stub(MobDev.Release.ShellMock, :file?, fn _ -> true end)
      Mox.stub(MobDev.Release.ShellMock, :mkdir_p, fn _ -> :ok end)
      Mox.stub(MobDev.Release.ShellMock, :rm_f, fn _ -> :ok end)
      test_pid = self()

      Mox.stub(MobDev.Release.ShellMock, :cmd, fn argv, _ ->
        cond do
          "-c" in argv ->
            send(test_pid, {:compile, Enum.at(argv, 3), List.last(argv), argv})
            {:ok, ""}

          Enum.at(argv, 3) == "nm" ->
            {:ok, "0000000000000000 T _nx_eigen_nif_init\n"}

          true ->
            {:ok, ""}
        end
      end)

      assert {:ok, info} =
               CppArchive.build(s, :ios_device,
                 out_dir: "/o",
                 erts_include: "/e",
                 deps_path: "/d"
               )

      compiles =
        for _ <- 1..4 do
          assert_receive {:compile, driver, src, argv}
          {src, {driver, argv}}
        end
        |> Map.new()

      for c <- ["/p/ggml.c", "/p/cpu/quants.c", "/p/cpu/arm/quants.c"] do
        {driver, argv} = compiles[c]
        assert driver == "clang"
        assert "-std=c11" in argv
        refute "-std=c++17" in argv
        refute "-stdlib=libc++" in argv
      end

      {driver, argv} = compiles["/p/whisper.cpp"]
      assert driver == "clang++"
      assert "-std=c++17" in argv
      refute "-std=c11" in argv

      assert [_, _, _, last] = Enum.uniq(info.objects)
      assert Path.basename(last) =~ ~r/^whisper-/
    end

    test "an Objective-C .m source compiles with clang and CFLAGS, .mm with clang++" do
      # An ObjC NIF archived beside an ObjC++ renderer (mob_scene3d, MOB-427):
      # through clang++ the .m would be Objective-C handed -std=gnu++17, which
      # clang rejects.
      s =
        spec(%{
          sources: ["/p/scene_nif.m", "/p/SceneView.mm"],
          cxxflags: ["-std=gnu++17"],
          cflags_ios: ["-fobjc-arc"]
        })

      Mox.stub(MobDev.Release.ShellMock, :file?, fn _ -> true end)
      Mox.stub(MobDev.Release.ShellMock, :mkdir_p, fn _ -> :ok end)
      Mox.stub(MobDev.Release.ShellMock, :rm_f, fn _ -> :ok end)
      test_pid = self()

      Mox.stub(MobDev.Release.ShellMock, :cmd, fn argv, _ ->
        cond do
          "-c" in argv ->
            send(test_pid, {:compile, Enum.at(argv, 3), List.last(argv), argv})
            {:ok, ""}

          Enum.at(argv, 3) == "nm" ->
            {:ok, "0000000000000000 T _nx_eigen_nif_init\n"}

          true ->
            {:ok, ""}
        end
      end)

      assert {:ok, _} =
               CppArchive.build(s, :ios_sim, out_dir: "/o", erts_include: "/e", deps_path: "/d")

      compiles =
        for _ <- 1..2, into: %{} do
          assert_receive {:compile, driver, src, argv}
          {src, {driver, argv}}
        end

      {driver, argv} = compiles["/p/scene_nif.m"]
      assert driver == "clang"
      assert "-fobjc-arc" in argv
      refute "-std=gnu++17" in argv

      {driver, argv} = compiles["/p/SceneView.mm"]
      assert driver == "clang++"
      assert "-std=gnu++17" in argv
    end
  end

  describe "build/3 — isolate_symbols (mocked shell)" do
    setup do
      Mox.stub(MobDev.Release.ShellMock, :file?, fn _ -> true end)
      Mox.stub(MobDev.Release.ShellMock, :mkdir_p, fn _ -> :ok end)
      Mox.stub(MobDev.Release.ShellMock, :rm_f, fn _ -> :ok end)
      :ok
    end

    defp stub_cmds(prelinked_nm) do
      test_pid = self()

      Mox.stub(MobDev.Release.ShellMock, :cmd, fn argv, _ ->
        send(test_pid, {:cmd, argv})

        cond do
          "-c" in argv ->
            {:ok, ""}

          Enum.at(argv, 3) == "nm" and String.ends_with?(List.last(argv), ".a") ->
            {:ok, "0 T _nx_eigen_nif_init\n"}

          Enum.at(argv, 3) == "nm" ->
            {:ok, prelinked_nm}

          true ->
            {:ok, ""}
        end
      end)
    end

    defp cmds_received(acc \\ []) do
      receive do
        {:cmd, argv} -> cmds_received([argv | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp build_isolated do
      CppArchive.build(spec(%{isolate_symbols: true}), :ios_sim,
        out_dir: "/o",
        erts_include: "/e",
        deps_path: "/d"
      )
    end

    test "prelinks the objects and archives only the prelinked object" do
      stub_cmds("0000000000000008 T _nx_eigen_nif_init\n                 U _enif_make_atom\n")

      assert {:ok, info} = build_isolated()
      cmds = cmds_received()
      prelinked = "/o/obj/aarch64-apple-iossimulator/nx_eigen_nif.prelinked.o"

      assert [ld] = Enum.filter(cmds, &(Enum.at(&1, 3) == "ld"))

      assert ld ==
               hd(
                 CppArchive.prelink_commands(
                   :ios_sim,
                   "nx_eigen_nif_init",
                   info.objects,
                   prelinked
                 )
               )

      assert ["-o", ^prelinked | objs] = Enum.drop_while(ld, &(&1 != "-o"))
      assert Enum.sort(objs) == Enum.sort(info.objects)

      assert [ar] = Enum.filter(cmds, &("rcs" in &1))
      assert Enum.drop(ar, 4) == ["rcs", "/o/libnx_eigen_nif.a", prelinked]
      assert Enum.find_index(cmds, &(&1 == ld)) < Enum.find_index(cmds, &(&1 == ar))
    end

    test "a symbol left global after the prelink fails the build before archiving" do
      stub_cmds(
        "0000000000000008 T _nx_eigen_nif_init\n0000000000000004 C _STATE_RESOURCE_TYPE\n"
      )

      assert {:error, {:precondition_failed, msg}} = build_isolated()
      assert msg =~ "C _STATE_RESOURCE_TYPE"
      refute Enum.any?(cmds_received(), &("rcs" in &1))
    end

    test "without isolate_symbols the compiled objects are archived directly, no ld" do
      stub_cmds("")

      assert {:ok, info} =
               CppArchive.build(spec(), :ios_sim,
                 out_dir: "/o",
                 erts_include: "/e",
                 deps_path: "/d"
               )

      cmds = cmds_received()
      refute Enum.any?(cmds, &(Enum.at(&1, 3) == "ld"))
      assert [ar] = Enum.filter(cmds, &("rcs" in &1))
      assert Enum.drop(ar, 6) == info.objects
    end
  end

  describe "build/3 — isolate_symbols with the real Xcode toolchain" do
    @describetag :macos_only
    @describetag :tmp_dir

    setup do
      Application.put_env(:mob_dev, :release_shell, MobDev.Release.Shell.System)
      :ok
    end

    # Two NIFs whose sources define the same globals: a function, an
    # initialized variable, and (built with -fno-common) a tentative one. The
    # init calls a function only the final link supplies, as enif_* is.
    defp clashing_source(module, value) do
      {"c",
       """
       int shared_state = #{value};
       int tentative;
       int helper(void) { return shared_state + tentative; }
       extern int enif_external_ref(void);
       int #{module}_nif_init(void) { return helper() + enif_external_ref(); }
       """}
    end

    # Two Objective-C NIFs defining the same class.
    defp objc_source(module, value) do
      {"m",
       """
       #import <Foundation/Foundation.h>
       @interface SameName : NSObject
       - (int)v;
       @end
       @implementation SameName
       - (int)v { return #{value}; }
       @end
       int #{module}_nif_init(void) { return [[SameName new] v]; }
       """}
    end

    defp real_build(tmp, module, {ext, source}, extra) do
      name = Atom.to_string(module)
      src = Path.join([tmp, "src", name, "#{name}.#{ext}"])
      File.mkdir_p!(Path.dirname(src))
      File.write!(src, source)

      spec =
        Map.merge(
          %{
            module: module,
            sources: [src],
            includes: [],
            cflags: ["-fno-common"],
            nm_symbol: "#{name}_nif_init"
          },
          extra
        )

      CppArchive.build(spec, :ios_sim,
        out_dir: Path.join(tmp, "out"),
        erts_include: Path.join(tmp, "erts/include"),
        deps_path: tmp
      )
    end

    # The app link: both init symbols are roots; a stub stands in for the BEAM.
    defp link_both(tmp, archives, flags \\ []) do
      beam = Path.join(tmp, "beam_stub.c")
      File.write!(beam, "int enif_external_ref(void) { return 0; }\n")

      System.cmd(
        "xcrun",
        ["-sdk", "iphonesimulator", "clang", "-arch", "arm64", "-mios-simulator-version-min=17.0"] ++
          ["-dynamiclib", "-Wl,-u,_iso_a_nif_init", "-Wl,-u,_iso_b_nif_init", beam] ++
          flags ++ archives ++ ["-o", Path.join(tmp, "app.dylib")],
        stderr_to_stdout: true
      )
    end

    test "two archives defining the same globals link together, each exporting only its init",
         %{tmp_dir: tmp} do
      assert {:ok, a} =
               real_build(tmp, :iso_a, clashing_source(:iso_a, 1), %{isolate_symbols: true})

      assert {:ok, b} =
               real_build(tmp, :iso_b, clashing_source(:iso_b, 2), %{isolate_symbols: true})

      for {info, sym} <- [{a, "_iso_a_nif_init"}, {b, "_iso_b_nif_init"}] do
        {nm, 0} = System.cmd("xcrun", ["nm", "-g", "-U", info.archive])

        globals =
          for line <- String.split(nm, "\n"), [_, _, name] <- [String.split(line)], do: name

        assert globals == [sym]
      end

      assert {out, 0} = link_both(tmp, [a.archive, b.archive])
      refute out =~ "duplicate symbol"

      # Each NIF kept its own storage for the shared name.
      {nm, 0} = System.cmd("xcrun", ["nm", Path.join(tmp, "app.dylib")])
      assert nm |> String.split("\n") |> Enum.count(&String.ends_with?(&1, " _shared_state")) == 2
    end

    test "the same archives without isolation do not link (the clash is real)", %{tmp_dir: tmp} do
      assert {:ok, a} = real_build(tmp, :iso_a, clashing_source(:iso_a, 1), %{})
      assert {:ok, b} = real_build(tmp, :iso_b, clashing_source(:iso_b, 2), %{})

      assert {out, status} = link_both(tmp, [a.archive, b.archive])
      assert status != 0
      assert out =~ "duplicate symbol"
    end

    test "a common symbol (-fcommon) fails the build, naming it", %{tmp_dir: tmp} do
      assert {:error, {:precondition_failed, msg}} =
               real_build(tmp, :iso_a, clashing_source(:iso_a, 1), %{
                 isolate_symbols: true,
                 cflags: ["-fcommon"]
               })

      assert msg =~ "C _tentative"
      assert msg =~ "-fno-common"
    end

    test "a hidden-visibility init fails the build, naming the attribute", %{tmp_dir: tmp} do
      assert {:error, {:precondition_failed, msg}} =
               real_build(tmp, :iso_a, clashing_source(:iso_a, 1), %{
                 isolate_symbols: true,
                 cflags: ["-fno-common", "-fvisibility=hidden"]
               })

      assert msg =~ ~s|visibility("default")|
    end

    test "an ObjC class two isolated NIFs both define stays a link error", %{tmp_dir: tmp} do
      assert {:ok, a} = real_build(tmp, :iso_a, objc_source(:iso_a, 1), %{isolate_symbols: true})
      assert {:ok, b} = real_build(tmp, :iso_b, objc_source(:iso_b, 2), %{isolate_symbols: true})

      assert {out, status} = link_both(tmp, [a.archive, b.archive], ["-framework", "Foundation"])
      assert status != 0
      assert out =~ "duplicate symbol '_OBJC_METACLASS_$_SameName'"
    end
  end

  describe "build/3 — android source precheck" do
    # The android happy-path compile sequence isn't unit-tested: android_precheck
    # validates the real NDK toolchain on disk (File.dir? + NdkVersion.installed?),
    # which would make the test non-hermetic in CI — same reason MobDev.NxEigenNif
    # only unit-tests its iOS sequence. The android compile argv + flags are
    # covered by cxxflags/3; here we cover the source precheck, which runs first.

    test "missing source files short-circuits to precondition_failed" do
      Mox.stub(MobDev.Release.ShellMock, :file?, fn _ -> false end)
      Mox.stub(MobDev.Release.ShellMock, :dir?, fn _ -> true end)

      assert {:error, {:precondition_failed, msg}} =
               CppArchive.build(spec(), :android_arm64,
                 out_dir: "/o",
                 erts_include: "/e",
                 deps_path: "/d",
                 ndk_root: "/fake/ndk"
               )

      assert msg =~ "sources missing"
    end
  end
end
