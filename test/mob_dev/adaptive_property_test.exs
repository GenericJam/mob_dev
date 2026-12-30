defmodule MobDev.AdaptivePropertyTest do
  # MOB-639. MobDev.Adaptive.parse_size_spec/2, the `mix mob.adaptive resize
  # SPEC` argument, for any input: a positive size or a clear error, never a
  # raise.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MobDev.Adaptive

  defp state(width, height, dpi), do: %Adaptive{physical_size: {width, height}, density: dpi}

  defp digits,
    do: map(one_of([integer(0..5_000), member_of([10 ** 20, 10 ** 400])]), &Integer.to_string/1)

  defp spec do
    one_of([
      map({digits(), digits()}, fn {w, h} -> "#{w}x#{h}" end),
      map(digits(), &"#{&1}dp"),
      digits(),
      map(digits(), &" #{&1}\n"),
      member_of([
        "",
        "reset",
        "x",
        "dp",
        "-600dp",
        "600 dp",
        "600DP",
        "1.5x2",
        "1200×1800",
        "١٢٠٠"
      ]),
      string(:printable, max_length: 12),
      string(:utf8, max_length: 12)
    ])
  end

  defp dpi, do: member_of([120, 160, 320, 420, 480, 560, 640])

  property "any spec is a positive size or an error message, never a raise" do
    check all spec <- spec(), height <- integer(1..4_000), dpi <- dpi() do
      case Adaptive.parse_size_spec(spec, state(1_000, height, dpi)) do
        {:ok, {w, h}} -> assert is_integer(w) and w > 0 and is_integer(h) and h > 0
        {:error, message} -> assert message != ""
      end
    end
  end

  property "WIDTHxHEIGHT is those pixels; WIDTH and WIDTHdp keep the physical height, dp at the display density" do
    check all w <- positive_integer(),
              h <- positive_integer(),
              height <- integer(1..4_000),
              dpi <- dpi() do
      state = state(1_000, height, dpi)

      assert Adaptive.parse_size_spec("#{w}x#{h}", state) == {:ok, {w, h}}
      assert Adaptive.parse_size_spec("#{w}", state) == {:ok, {w, height}}
      assert {:ok, {px, ^height}} = Adaptive.parse_size_spec("#{w}dp", state)
      # The nearest pixel to w dp: within half a pixel of w * dpi / 160.
      assert abs(px * 160 - w * dpi) <= 80
    end
  end

  # The property's shrunk case: a dp width too large for a float raised
  # ArithmeticError from round/1.
  test "a dp width too large for a float is a size, not a raise" do
    assert Adaptive.parse_size_spec("#{10 ** 400}dp", state(1_000, 1, 120)) ==
             {:ok, {75 * 10 ** 398, 1}}
  end
end
