defmodule Phosphor.ModeTest do
  use ExUnit.Case, async: true

  alias Phosphor.Mode

  defp sample_4k60 do
    %Mode{
      clock: 533_280,
      hdisplay: 3840,
      hsync_start: 3888,
      hsync_end: 3920,
      htotal: 4000,
      hskew: 0,
      vdisplay: 2160,
      vsync_start: 2163,
      vsync_end: 2168,
      vtotal: 2222,
      vscan: 0,
      vrefresh: 60,
      flags: 0x05,
      type: 0x48,
      name: "3840x2160"
    }
  end

  defp sample_1080p60 do
    %Mode{
      clock: 148_500,
      hdisplay: 1920,
      hsync_start: 2008,
      hsync_end: 2052,
      htotal: 2200,
      hskew: 0,
      vdisplay: 1080,
      vsync_start: 1084,
      vsync_end: 1089,
      vtotal: 1125,
      vscan: 0,
      vrefresh: 60,
      flags: 0x05,
      type: 0x40,
      name: "1920x1080"
    }
  end

  test "encodes and decodes 68-byte drm_mode_modeinfo blobs losslessly" do
    mode = sample_4k60()
    blob = Mode.to_blob(mode)
    assert byte_size(blob) == 68
    assert {:ok, decoded} = Mode.from_blob(blob)
    assert decoded == mode
    assert to_string(mode) == "3840x2160@60.0Hz"
    assert inspect(mode) == "#Phosphor.Mode<3840x2160@60.0Hz preferred>"
  end

  test "rejects malformed mode blobs" do
    assert Mode.from_blob(<<1, 2, 3>>) == {:error, :invalid_mode_blob}
  end

  test "computes refresh rate, preferred flag, and interlaced flag" do
    m4k = sample_4k60()
    assert Mode.preferred?(m4k)
    refute Mode.interlaced?(m4k)
    assert Mode.refresh_hz(m4k) == 60.0

    interlaced = %{sample_1080p60() | clock: 74_250, flags: 0x15}
    assert Mode.interlaced?(interlaced)
    assert Mode.refresh_hz(interlaced) == 60.0
  end

  test "prefers highest refresh rate for {w, h} and closest refresh for {w, h, hz}" do
    m4k30_pref = %{sample_4k60() | clock: 266_640, vrefresh: 30, type: 0x48}
    m4k60_nonpref = %{sample_4k60() | type: 0x40}
    m4k5994 = %{sample_4k60() | clock: 532_747, vrefresh: 60, type: 0x40}
    m1080 = sample_1080p60()
    m1080i = %{m1080 | flags: 0x15, type: 0x40}
    modes = [m1080i, m4k30_pref, m4k60_nonpref, m4k5994, m1080]

    assert Mode.find(modes, :preferred) == {:ok, m4k30_pref}
    assert Mode.find(modes, {3840, 2160}) == {:ok, m4k60_nonpref}
    assert Mode.find(modes, {3840, 2160, 59.94}) == {:ok, m4k5994}
    assert Mode.find(modes, {3840, 2160, 30}) == {:ok, m4k30_pref}
    assert Mode.find(modes, {1920, 1080, 60}) == {:ok, m1080}
    assert Mode.find(modes, {2560, 1440}) == {:error, :mode_not_found}
    assert Mode.find([], :preferred) == {:error, :mode_not_found}
  end
end
