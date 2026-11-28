defmodule MobDev.Plugin.ManifestTest do
  use ExUnit.Case, async: true

  alias MobDev.Plugin.Manifest

  @valid %{name: :mob_demo, mob_version: "~> 0.6", plugin_spec_version: 1}

  defmodule ManifestTestSelfTest do
    @moduledoc false
    def run(_ctx), do: :pass
  end

  # ExUnit.CaptureLog hears every process's log events while `fun` runs, and
  # this module is async: a sibling test's "unknown key(s)" warning lands in
  # the capture and trips a `refute` (MOB-290). Manifest.validate/1 logs from
  # the caller's process, so only this test's events are formatted.
  defmodule OwnProcessLog do
    @moduledoc false
    def format(%{meta: %{pid: pid}} = event, {pid, {formatter, config}}),
      do: formatter.format(event, config)

    def format(_event, _config), do: []
  end

  defp capture_own_log(fun) do
    ExUnit.CaptureLog.capture_log(
      [formatter: {OwnProcessLog, {self(), Logger.default_formatter()}}],
      fun
    )
  end

  describe "load/1" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "mob_manifest_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(dir, "priv"))
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "returns nil when no manifest file exists (tier-0 plugin)", %{dir: dir} do
      assert {:ok, nil} = Manifest.load(dir)
    end

    test "reads and returns a manifest map", %{dir: dir} do
      File.write!(Path.join(dir, "priv/mob_plugin.exs"), inspect(@valid))
      assert {:ok, %{name: :mob_demo}} = Manifest.load(dir)
    end

    test "errors when the file does not evaluate to a map", %{dir: dir} do
      File.write!(Path.join(dir, "priv/mob_plugin.exs"), ":not_a_map")
      assert {:error, msg} = Manifest.load(dir)
      assert msg =~ "must evaluate to a map"
    end

    test "errors (does not raise) on a malformed manifest file", %{dir: dir} do
      File.write!(Path.join(dir, "priv/mob_plugin.exs"), "%{name: :x,,,}")
      assert {:error, msg} = Manifest.load(dir)
      assert msg =~ "failed to evaluate"
    end
  end

  describe "validate/1 android.manifest_application_snippets + res_files" do
    test "accepts well-formed snippets and res_files" do
      m =
        Map.put(@valid, :android, %{
          manifest_application_snippets: [~s(<service android:name="io.x.Svc"/>)],
          res_files: ["priv/native/android/res/xml/svc.xml"]
        })

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects non-list / non-string snippets" do
      assert {:error, errs} =
               Manifest.validate(
                 Map.put(@valid, :android, %{manifest_application_snippets: "<x/>"})
               )

      assert Enum.any?(errs, &(&1 =~ "manifest_application_snippets"))

      assert {:error, errs2} =
               Manifest.validate(
                 Map.put(@valid, :android, %{manifest_application_snippets: ["", :nope]})
               )

      assert Enum.any?(errs2, &(&1 =~ "manifest_application_snippets"))
    end

    test "rejects res_files without a res segment (dest can't be derived)" do
      assert {:error, errs} =
               Manifest.validate(Map.put(@valid, :android, %{res_files: ["priv/xml/svc.xml"]}))

      assert Enum.any?(errs, &(&1 =~ "res"))
    end

    test "rejects a non-list res_files" do
      assert {:error, errs} =
               Manifest.validate(Map.put(@valid, :android, %{res_files: "res/xml/x.xml"}))

      assert Enum.any?(errs, &(&1 =~ "res_files"))
    end

    test "rejects a res_files path containing .. (path traversal)" do
      assert {:error, errs} =
               Manifest.validate(
                 Map.put(@valid, :android, %{res_files: ["x/res/../../../build.gradle"]})
               )

      assert Enum.any?(errs, &(&1 =~ ".." or &1 =~ "traversal"))
    end
  end

  describe "validate/1" do
    test "nil (no manifest) is valid" do
      assert {:ok, nil} = Manifest.validate(nil)
    end

    test "accepts a manifest with the three required fields" do
      assert {:ok, @valid} = Manifest.validate(@valid)
    end

    test "rejects a missing/invalid name" do
      assert {:error, errs} = Manifest.validate(Map.delete(@valid, :name))
      assert Enum.any?(errs, &(&1 =~ ":name"))
    end

    test "rejects an invalid mob_version requirement" do
      assert {:error, errs} = Manifest.validate(%{@valid | mob_version: "not a req"})
      assert Enum.any?(errs, &(&1 =~ ":mob_version"))
    end

    test "rejects an unsupported plugin_spec_version" do
      assert {:error, errs} = Manifest.validate(%{@valid | plugin_spec_version: 99})
      assert Enum.any?(errs, &(&1 =~ "plugin_spec_version"))
    end

    test "accepts spec version 2 (code-generated plugins)" do
      m = %{@valid | plugin_spec_version: 2}
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "warns (but still validates) on an unknown top-level key" do
      m = Map.put(@valid, :styles, [%{name: :mob_theme_x, theme: ThemeX}])

      log = capture_own_log(fn -> assert {:ok, ^m} = Manifest.validate(m) end)

      assert log =~ "unknown key"
      assert log =~ "styles"
      assert log =~ "MOB_STYLES.md"
    end

    test "does not warn when every key is recognized" do
      log = capture_own_log(fn -> assert {:ok, @valid} = Manifest.validate(@valid) end)

      refute log =~ "unknown key"
    end

    test "does not pile an unknown-key warning on top of an unsupported spec version" do
      m = @valid |> Map.put(:plugin_spec_version, 99) |> Map.put(:styles, [])

      log = capture_own_log(fn -> Manifest.validate(m) end)

      refute log =~ "unknown key"
    end

    test "does not warn on recognized keys that validate/1 has no check for" do
      m =
        Map.merge(@valid, %{
          description: "Haptics",
          version: "0.1.0",
          tags: ~w(MishkaChip),
          host_config_keys: [:ash_domains],
          setup: []
        })

      log = capture_own_log(fn -> assert {:ok, ^m} = Manifest.validate(m) end)

      refute log =~ "unknown key"
    end

    test "reports every problem at once, not just the first" do
      assert {:error, errs} = Manifest.validate(%{plugin_spec_version: "nope"})
      assert [_, _, _] = errs
      assert Enum.any?(errs, &(&1 =~ ":name"))
      assert Enum.any?(errs, &(&1 =~ ":mob_version"))
      assert Enum.any?(errs, &(&1 =~ "plugin_spec_version"))
    end

    test "rejects a non-map manifest" do
      assert {:error, _} = Manifest.validate("nope")
    end

    test "selftest names a module; a compiled one must export run/1" do
      # Not compiled anywhere: only the name can be checked.
      m = Map.put(@valid, :selftest, MobDemo.SelfTest)
      log = capture_own_log(fn -> assert {:ok, ^m} = Manifest.validate(m) end)
      refute log =~ "unknown key"

      # Loadable, and a real Mob.Plugin.SelfTest shape.
      assert {:ok, _} = Manifest.validate(Map.put(@valid, :selftest, ManifestTestSelfTest))

      # Loadable but not a self-test: the module exists, run/1 does not.
      assert {:error, [err]} = Manifest.validate(Map.put(@valid, :selftest, Manifest))
      assert err =~ "does not export run/1"

      assert {:error, [err]} = Manifest.validate(Map.put(@valid, :selftest, "MobDemo.SelfTest"))
      assert err =~ "selftest must be a module"

      assert {:error, [err]} = Manifest.validate(Map.put(@valid, :selftest, :mob_demo_nif))
      assert err =~ "must be an Elixir module"
    end

    test "accepts a permissions list with capability + optional ios handler" do
      m =
        Map.put(@valid, :permissions, [
          %{capability: :location, ios: %{handler: "mob_location_request_permission"}},
          %{capability: :sensors}
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects permissions that isn't a list" do
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :permissions, %{capability: :x}))
      assert Enum.any?(errs, &(&1 =~ "permissions must be a list"))
    end

    test "rejects a permissions entry without a :capability atom" do
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :permissions, [%{ios: %{}}]))
      assert Enum.any?(errs, &(&1 =~ ":capability"))
    end

    test "rejects a permissions entry whose :ios lacks a :handler string" do
      m = Map.put(@valid, :permissions, [%{capability: :location, ios: %{}}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ ":handler"))
    end

    test "accepts nif entries with a valid :platform (cross-platform plugin)" do
      m =
        Map.put(@valid, :nifs, [
          %{module: :mob_location_nif, native_dir: "priv/native/ios", platform: :ios},
          %{
            module: :mob_location_nif,
            native_dir: "priv/native/jni",
            lang: :zig,
            platform: :android
          },
          %{module: :shared_nif}
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a nif entry with an invalid :platform" do
      m = Map.put(@valid, :nifs, [%{module: :x, platform: :windows}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ ":platform must be :ios or :android"))
    end

    test "rejects a nif entry that is not a map" do
      m = Map.put(@valid, :nifs, ["not_a_map"])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "nifs entry #0 must be a map"))
    end

    test "accepts a valid lang: :cpp_archive nif entry" do
      m =
        Map.put(@valid, :nifs, [
          %{
            module: :nx_eigen,
            lang: :cpp_archive,
            sources: ["c_src/nx_eigen_nif.cpp", "c_src/nx_eigen_fft_eigen.cpp"],
            includes: ["c_src", {:dep, :nx_eigen, "eigen-3.4.0"}],
            cxxflags: ["-std=c++17", "-O3"],
            nm_symbol: "nx_eigen_nif_init"
          }
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "accepts a cpp_archive entry with only the required fields" do
      m =
        Map.put(@valid, :nifs, [
          %{module: :foo, lang: :cpp_archive, sources: ["a.cpp"], nm_symbol: "foo_nif_init"}
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a cpp_archive whose nm_symbol disagrees with <module>_nif_init" do
      # The exact bug device-verify caught: driver table derives nx_eigen_nif_init
      # from the module, archive exports a different symbol → link failure.
      m =
        Map.put(@valid, :nifs, [
          %{
            module: :nx_eigen_nif,
            lang: :cpp_archive,
            sources: ["a.cpp"],
            nm_symbol: "nx_eigen_nif_init"
          }
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "must be \"nx_eigen_nif_nif_init\""))
    end

    test "rejects a cpp_archive entry missing :sources" do
      m = Map.put(@valid, :nifs, [%{module: :x, lang: :cpp_archive, nm_symbol: "x_init"}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "cpp_archive requires a non-empty :sources"))
    end

    test "rejects a cpp_archive entry with an empty :sources list" do
      m =
        Map.put(@valid, :nifs, [
          %{module: :x, lang: :cpp_archive, sources: [], nm_symbol: "x_init"}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "cpp_archive requires a non-empty :sources"))
    end

    test "accepts {:dep, name, subpath} source tokens (dep-sourced C++)" do
      m =
        Map.put(@valid, :nifs, [
          %{
            module: :nx_eigen,
            lang: :cpp_archive,
            sources: [{:dep, :nx_eigen, "c_src/nx_eigen_nif.cpp"}, "c_src/fft.cpp"],
            nm_symbol: "nx_eigen_nif_init"
          }
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a cpp_archive entry with a bogus source entry" do
      m =
        Map.put(@valid, :nifs, [
          %{module: :x, lang: :cpp_archive, sources: [:nope], nm_symbol: "x_init"}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "path strings or {:dep"))
    end

    test "rejects a cpp_archive entry missing :nm_symbol" do
      m = Map.put(@valid, :nifs, [%{module: :x, lang: :cpp_archive, sources: ["a.cpp"]}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "cpp_archive requires an :nm_symbol"))
    end

    test "rejects a cpp_archive entry missing :module" do
      # Without :module, Merge.static_archives silently drops the entry (its
      # comprehension guards on is_atom(nif[:module])) — fail-open. Catch it.
      m =
        Map.put(@valid, :nifs, [
          %{lang: :cpp_archive, sources: ["a.cpp"], nm_symbol: "x_nif_init"}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "cpp_archive requires a lowercase :module atom"))
    end

    test "rejects a cpp_archive entry with a non-atom :module" do
      # A non-atom :module is dropped at merge; nil would build libnil.a.
      m =
        Map.put(@valid, :nifs, [
          %{module: "x", lang: :cpp_archive, sources: ["a.cpp"], nm_symbol: "x_nif_init"}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "cpp_archive requires a lowercase :module atom"))
    end

    test "rejects a cpp_archive entry with a nil :module" do
      m =
        Map.put(@valid, :nifs, [
          %{module: nil, lang: :cpp_archive, sources: ["a.cpp"], nm_symbol: "x_nif_init"}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "cpp_archive requires a lowercase :module atom"))
    end

    test "rejects a cpp_archive entry with an aliased (uppercase) :module" do
      # Foo.Bar would yield a wrong-named libElixir.Foo.Bar.a downstream.
      m =
        Map.put(@valid, :nifs, [
          %{module: Foo.Bar, lang: :cpp_archive, sources: ["a.cpp"], nm_symbol: "x_nif_init"}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "lowercase NIF atom"))
    end
  end

  describe "validate/1 cpp_archive :prebuilt (MOB-427)" do
    @sha String.duplicate("a1", 32)

    defp archive(extra) do
      Map.put(@valid, :nifs, [
        Map.merge(
          %{
            module: :scene_nif,
            lang: :cpp_archive,
            platform: :ios,
            sources: ["priv/native/ios/scene_nif.m", "priv/native/ios/SceneView.mm"],
            nm_symbol: "scene_nif_nif_init"
          },
          extra
        )
      ])
    end

    defp prebuilt(extra \\ %{}) do
      Map.merge(
        %{
          url: "https://example.com/fil-ios.tgz",
          sha256: @sha,
          static_libs: %{ios_sim: ["fil/lib/sim/libfil.a"], ios_device: ["fil/lib/dev/libfil.a"]}
        },
        extra
      )
    end

    defp errors_for(m) do
      case Manifest.validate(m) do
        {:ok, _} -> []
        {:error, errs} -> errs
      end
    end

    test "accepts a pinned bundle with {:prebuilt, _} includes" do
      m =
        archive(%{
          includes: ["priv/native/ios", {:prebuilt, "fil/include"}],
          prebuilt: prebuilt()
        })

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "a {:prebuilt, _} include needs a :prebuilt bundle" do
      assert Enum.any?(
               errors_for(archive(%{includes: [{:prebuilt, "fil/include"}]})),
               &(&1 =~ "include needs a :prebuilt bundle")
             )
    end

    test "includes reject anything but paths and tokens, and prebuilt paths escaping the bundle" do
      for bad <- [[:nope], [{:prebuilt, "../outside"}], [{:prebuilt, "/abs"}]] do
        errs = errors_for(archive(%{includes: bad, prebuilt: prebuilt()}))
        assert Enum.any?(errs, &(&1 =~ "cpp_archive includes must be")), inspect(bad)
      end
    end

    test "the url must be https and the sha256 exact" do
      assert Enum.any?(
               errors_for(archive(%{prebuilt: prebuilt(%{url: "http://example.com/f.tgz"})})),
               &(&1 =~ ":url must be an https:// URL")
             )

      assert Enum.any?(
               errors_for(archive(%{prebuilt: Map.delete(prebuilt(), :sha256)})),
               &(&1 =~ "requires a :sha256")
             )

      assert Enum.any?(
               errors_for(archive(%{prebuilt: prebuilt(%{sha256: String.upcase(@sha)})})),
               &(&1 =~ "64 lowercase hex")
             )
    end

    test "static_libs keys are CppArchive targets and values bundle-relative path lists" do
      assert Enum.any?(
               errors_for(archive(%{prebuilt: prebuilt(%{static_libs: %{ios: ["a.a"]}})})),
               &(&1 =~ "static_libs key :ios is not one of")
             )

      assert Enum.any?(
               errors_for(archive(%{prebuilt: prebuilt(%{static_libs: %{ios_sim: ["../a.a"]}})})),
               &(&1 =~ "relative paths inside the bundle")
             )

      assert Enum.any?(
               errors_for(archive(%{prebuilt: prebuilt(%{static_libs: ["a.a"]})})),
               &(&1 =~ "static_libs must be a map")
             )
    end

    test "a non-map :prebuilt is rejected" do
      assert Enum.any?(
               errors_for(archive(%{prebuilt: "https://example.com/f.tgz"})),
               &(&1 =~ ":prebuilt must be a map")
             )
    end

    test ":isolate_symbols accepts a boolean and rejects anything else" do
      for flag <- [true, false] do
        m = archive(%{isolate_symbols: flag})
        assert {:ok, ^m} = Manifest.validate(m)
      end

      for bad <- ["yes", 1, nil] do
        assert Enum.any?(
                 errors_for(archive(%{isolate_symbols: bad})),
                 &(&1 =~ ":isolate_symbols must be true or false")
               ),
               inspect(bad)
      end
    end
  end

  describe "tier/1" do
    test "no manifest is tier 0" do
      assert Manifest.tier(nil) == 0
    end

    test "minimal manifest (no capability sections) is the tier-1 floor" do
      assert Manifest.tier(@valid) == 1
    end

    test "NIFs are tier 1" do
      assert Manifest.tier(Map.put(@valid, :nifs, [])) == 1
    end

    test "ui_components are tier 2" do
      assert Manifest.tier(Map.put(@valid, :ui_components, [])) == 2
    end

    test "permissions are tier 1 (native capability)" do
      assert Manifest.tier(Map.put(@valid, :permissions, [%{capability: :location}])) == 1
    end

    test "screens are tier 3" do
      assert Manifest.tier(Map.put(@valid, :screens, [])) == 3
    end

    test "screens_generator (spec 2) is tier 3" do
      assert Manifest.tier(Map.put(@valid, :screens_generator, {M, :f, []})) == 3
    end

    test "lifecycle is tier 4" do
      assert Manifest.tier(Map.put(@valid, :lifecycle, %{})) == 4
    end

    test "highest matching section wins" do
      m = @valid |> Map.put(:nifs, []) |> Map.put(:ui_components, []) |> Map.put(:lifecycle, %{})
      assert Manifest.tier(m) == 4
    end
  end

  describe "hot_pushable/1" do
    test "no manifest (pure Elixir tier 0) is hot-pushable" do
      assert Manifest.hot_pushable(nil) == true
    end

    test "minimal manifest with no native sections is hot-pushable" do
      assert Manifest.hot_pushable(@valid) == true
    end

    test "NIF plugin is not hot-pushable" do
      assert Manifest.hot_pushable(Map.put(@valid, :nifs, [])) == false
    end

    test "a NATIVE-backed visual plugin is not hot-pushable" do
      native = [%{tag: "Sig", atom: :sig, ios: %{view_module: "Sig_View"}}]
      assert Manifest.hot_pushable(Map.put(@valid, :ui_components, native)) == false
    end

    test "an expand-only (pure-Elixir composite) visual plugin IS hot-pushable" do
      comps = [%{tag: "Card", atom: :card, expand: {Kit, :card}}]
      assert Manifest.hot_pushable(Map.put(@valid, :ui_components, comps)) == true
      # …and still classifies as tier 2 (visual).
      assert Manifest.tier(Map.put(@valid, :ui_components, comps)) == 2
    end

    test "native + Elixir screens is partial" do
      m = @valid |> Map.put(:nifs, []) |> Map.put(:screens, [])
      assert Manifest.hot_pushable(m) == :partial
    end

    test "pure-Elixir screens (no native) is hot-pushable" do
      assert Manifest.hot_pushable(Map.put(@valid, :screens, [])) == true
    end
  end

  describe "validate/1 — tier 3 sections" do
    @v2 %{name: :p, mob_version: "~> 0.6", plugin_spec_version: 2}

    test "accepts a valid static screens list" do
      m = Map.put(@valid, :screens, [%{module: MyPlugin.ListScreen, default_route: "/p/list"}])
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a screen entry missing module or default_route" do
      m = Map.put(@valid, :screens, [%{module: MyPlugin.ListScreen}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "screens entry"))
    end

    test "rejects screens that is not a list" do
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :screens, :nope))
      assert Enum.any?(errs, &(&1 =~ "screens must be a list"))
    end

    test "accepts a screens_generator MFA on spec v2" do
      m = Map.put(@v2, :screens_generator, {MyPlugin.Gen, :generate, []})
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects screens_generator on spec v1 (needs v2)" do
      m = Map.put(@valid, :screens_generator, {MyPlugin.Gen, :generate, []})
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "requires plugin_spec_version: 2"))
    end

    test "rejects declaring both static screens and a generator" do
      m =
        @v2
        |> Map.put(:screens, [%{module: A, default_route: "/a"}])
        |> Map.put(:screens_generator, {G, :g, []})

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "mutually exclusive"))
    end

    test "rejects a malformed screens_generator (not an MFA)" do
      m = Map.put(@v2, :screens_generator, "Gen.generate")
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "must be an {Module, :function, args} tuple"))
    end

    test "accepts valid migrations" do
      m =
        Map.put(@valid, :migrations, %{
          repo_namespace: "p_",
          migrations_dir: "priv/repo/migrations"
        })

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects migrations missing keys" do
      m = Map.put(@valid, :migrations, %{repo_namespace: "p_"})
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "migrations must be a map"))
    end

    test "accepts assets with font and image path lists" do
      m = Map.put(@valid, :assets, %{fonts: ["priv/assets/x.ttf"], images: ["priv/assets/y.png"]})
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects assets with a non-string path" do
      m = Map.put(@valid, :assets, %{fonts: [:not_a_path]})
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "assets.fonts must be a list of path strings"))
    end

    test "accepts a default_font whose :file references one of the plugin's own assets.fonts" do
      m =
        @valid
        |> Map.put(:assets, %{fonts: ["priv/fonts/PluginFont-Regular.ttf"]})
        |> Map.put(:default_font, %{
          family: "PluginFont-Regular",
          file: "priv/fonts/PluginFont-Regular.ttf"
        })

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a default_font whose :file is not present in assets.fonts" do
      m =
        @valid
        |> Map.put(:assets, %{fonts: ["priv/fonts/PluginFont-Regular.ttf"]})
        |> Map.put(:default_font, %{family: "PluginFont-Regular", file: "priv/fonts/Other.ttf"})

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "default_font.file must be one of assets.fonts"))
    end

    test "rejects a default_font when the plugin declares no assets.fonts at all" do
      m =
        Map.put(@valid, :default_font, %{
          family: "PluginFont-Regular",
          file: "priv/fonts/PluginFont-Regular.ttf"
        })

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "default_font.file must be one of assets.fonts"))
    end

    test "rejects a default_font missing :family or :file" do
      m = Map.put(@valid, :default_font, %{family: "PluginFont-Regular"})
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "default_font must be %{family: string, file: string}"))
    end

    test "rejects a default_font with extra keys" do
      m =
        @valid
        |> Map.put(:assets, %{fonts: ["priv/fonts/PluginFont-Regular.ttf"]})
        |> Map.put(:default_font, %{
          family: "PluginFont-Regular",
          file: "priv/fonts/PluginFont-Regular.ttf",
          weight: "bold"
        })

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "default_font must have only :family and :file keys"))
    end

    test "rejects a non-map default_font" do
      m = Map.put(@valid, :default_font, "priv/fonts/PluginFont-Regular.ttf")
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "default_font must be %{family: string, file: string}"))
    end
  end

  describe "validate/1 — tier 4 sections" do
    test "accepts a full lifecycle map" do
      lc = %{
        on_start: {P, :start, []},
        supervised: [P.Worker, {P.Other, []}],
        on_resume: {P, :on_resume, []},
        on_background: {P, :on_background, []}
      }

      m = Map.put(@valid, :lifecycle, lc)
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a non-MFA lifecycle.on_start" do
      m = Map.put(@valid, :lifecycle, %{on_start: :start})
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "lifecycle.on_start"))
    end

    test "rejects a non-list lifecycle.supervised" do
      m = Map.put(@valid, :lifecycle, %{supervised: P.Worker})
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "lifecycle.supervised must be a list"))
    end

    test "accepts a valid settings schema with editor screen" do
      settings = %{
        schema: [
          %{key: :sound, type: :boolean, default: true},
          %{key: :channel, type: :string, default: "#general"}
        ],
        editor_screen: P.SettingsScreen
      }

      m = Map.put(@valid, :settings, settings)
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects an unsupported setting type" do
      settings = %{schema: [%{key: :x, type: :float, default: 1.0}]}
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :settings, settings))
      assert Enum.any?(errs, &(&1 =~ ":type must be one of"))
    end

    test "rejects a setting entry without a default" do
      settings = %{schema: [%{key: :x, type: :integer}]}
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :settings, settings))
      assert Enum.any?(errs, &(&1 =~ "requires a :default"))
    end

    test "accepts notification handlers with map and predicate-MFA matches" do
      notes = %{
        handlers: [
          %{match: %{type: "chat"}, handler: {P.Notif, :handle, 1}},
          %{match: {P.Notif, :matches?, 1}, handler: {P.Notif, :catch_all, 1}}
        ]
      }

      m = Map.put(@valid, :notifications, notes)
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a notification handler whose handler is an args-MFA not arity" do
      notes = %{handlers: [%{match: %{type: "x"}, handler: {P, :h, []}}]}
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :notifications, notes))
      assert Enum.any?(errs, &(&1 =~ ":handler must be a {Module, :function, arity} tuple"))
    end

    test "rejects a notification handler with a bad match" do
      notes = %{handlers: [%{match: "chat", handler: {P, :h, 1}}]}
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :notifications, notes))

      assert Enum.any?(
               errs,
               &(&1 =~ ":match must be a map or a {Module, :function, arity} predicate")
             )
    end
  end

  describe "host_requirements" do
    test "accepts a list of non-empty strings (optional key)" do
      m = Map.put(@valid, :host_requirements, ["add <service .../> to AndroidManifest"])
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "rejects a non-list" do
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :host_requirements, "oops"))
      assert Enum.any?(errs, &(&1 =~ "host_requirements must be a list"))
    end

    test "rejects empty or non-string entries" do
      assert {:error, errs} = Manifest.validate(Map.put(@valid, :host_requirements, ["ok", ""]))
      assert Enum.any?(errs, &(&1 =~ "non-empty strings"))

      assert {:error, errs} =
               Manifest.validate(Map.put(@valid, :host_requirements, [:not_a_string]))

      assert Enum.any?(errs, &(&1 =~ "non-empty strings"))
    end
  end

  describe "ui_components validation (native XOR expand)" do
    test "a native-backed entry validates" do
      m =
        Map.put(@valid, :ui_components, [
          %{tag: "Sig", atom: :sig, ios: %{view_module: "Sig_View"}}
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "an expand entry ({Module, :function}) validates" do
      m =
        Map.put(@valid, :ui_components, [
          %{tag: "MishkaCombobox", atom: :mishka_combobox, expand: {Mishka.Combobox, :expand}}
        ])

      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "neither native nor expand is an error" do
      m = Map.put(@valid, :ui_components, [%{tag: "X", atom: :x}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "needs native backing"))
    end

    test "mixing expand with native backing is an error" do
      m =
        Map.put(@valid, :ui_components, [
          %{tag: "X", atom: :x, expand: {M, :f}, ios: %{view_module: "V"}}
        ])

      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "pick one"))
    end

    test "a malformed expand value is an error" do
      m = Map.put(@valid, :ui_components, [%{tag: "X", atom: :x, expand: :nope}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ "must be {Module, :function}"))
    end

    test "a tag-less entry is an error" do
      m = Map.put(@valid, :ui_components, [%{atom: :x, expand: {M, :f}}])
      assert {:error, errs} = Manifest.validate(m)
      assert Enum.any?(errs, &(&1 =~ ":tag string"))
    end
  end
end
