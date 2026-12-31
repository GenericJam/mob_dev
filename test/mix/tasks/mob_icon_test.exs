defmodule Mix.Tasks.Mob.IconTest do
  # The task works on the current directory.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Mob.Icon

  setup do
    tmp = Path.join(System.tmp_dir!(), "mob_icon_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "android"))
    File.write!(Path.join(tmp, "mix.exs"), "")
    Image.new!(64, 64, color: :red) |> Image.write!(Path.join(tmp, "source.png"))

    shape = Image.new!(32, 32, color: :black) |> Image.add_alpha!(255)

    Image.new!(64, 64, color: :black)
    |> Image.add_alpha!(0)
    |> Image.compose!(shape, x: 16, y: 16)
    |> Image.write!(Path.join(tmp, "mono.png"))

    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp, res: Path.join(tmp, "android/app/src/main/res")}
  end

  defp run(tmp, argv), do: File.cd!(tmp, fn -> capture_io(fn -> Icon.run(argv) end) end)

  test "--monochrome reaches the adaptive icon", %{tmp: tmp, res: res} do
    out = run(tmp, ~w(--source source.png --adaptive --monochrome mono.png))

    assert out =~ "ic_launcher_monochrome.png"
    assert File.exists?(Path.join(res, "mipmap-xxxhdpi/ic_launcher_monochrome.png"))
    assert File.read!(Path.join(res, "mipmap-anydpi-v26/ic_launcher.xml")) =~ "<monochrome "
  end

  test "without --monochrome no layer is written", %{tmp: tmp, res: res} do
    refute run(tmp, ~w(--source source.png --adaptive)) =~ "monochrome"
    assert Path.wildcard(Path.join(res, "**/*monochrome*")) == []
    refute File.read!(Path.join(res, "mipmap-anydpi-v26/ic_launcher.xml")) =~ "monochrome"
  end

  test "--monochrome without --adaptive writes nothing and says why", %{tmp: tmp, res: res} do
    assert_raise Mix.Error, ~r/add --adaptive/, fn ->
      run(tmp, ~w(--source source.png --monochrome mono.png))
    end

    refute File.exists?(res)
  end

  test "a rejected --monochrome image leaves the existing icons alone", %{tmp: tmp, res: res} do
    icon = Path.join(res, "mipmap-mdpi/ic_launcher.png")
    File.mkdir_p!(Path.dirname(icon))
    File.write!(icon, "mine")

    # source.png has no alpha channel.
    assert_raise Mix.Error, ~r/no fully transparent background/, fn ->
      run(tmp, ~w(--source source.png --adaptive --monochrome source.png))
    end

    assert File.read!(icon) == "mine"
    assert tmp |> Path.join("android/**/*.*") |> Path.wildcard() == [icon]
  end

  test "--monochrome without a value writes nothing", %{tmp: tmp, res: res} do
    for argv <- [
          ~w(--source source.png --adaptive --monochrome),
          ~w(--source source.png --monochrome --adaptive)
        ] do
      assert_raise Mix.Error, ~r/--monochrome needs the path/, fn -> run(tmp, argv) end
    end

    refute File.exists?(res)
  end

  test "a missing --monochrome file writes nothing", %{tmp: tmp, res: res} do
    assert_raise Mix.Error, ~r/Monochrome file not found: nope\.png/, fn ->
      run(tmp, ~w(--source source.png --adaptive --monochrome nope.png))
    end

    refute File.exists?(res)
  end
end
