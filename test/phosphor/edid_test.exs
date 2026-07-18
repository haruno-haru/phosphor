defmodule Phosphor.EDIDTest do
  use ExUnit.Case, async: true

  alias Phosphor.EDID

  # Real 256-byte 4K60 HDR10 portable monitor EDID (WCS SU13TO, CTA-861 extension)
  @sample_hdr10_edid Base.decode16!(
                       "00ffffffffffff005c7342a20101010104220103b21d11782eee91a3544c9926" <>
                         "0f5054210800d1c0a9c081c00101010101010101010150d000a0f0703e803020" <>
                         "350026a61000001a286800a0f0703e803020350026a61000001a000000fc0053" <>
                         "553133544f0a202020202020000000fd00173c173c3f000a20202020202001b9" <>
                         "020358f253900102030405131f2021223c3d3e5d5e5f6061e200d5e305c00023" <>
                         "097f0783010000e50f00000c006d030c001000387e20006001020367d85dc401" <>
                         "7e8801e606050169694f6d1a00000201173ce60000000000565e00a0a0a02950" <>
                         "3020350026a61000001a023a801871382d40582c450026a61000001a000000cc",
                       case: :lower
                     )

  test "parses base EDID and CTA-861 HDR10 / HDMI 2.0 / CEC metadata" do
    assert {:ok, edid} = EDID.parse(@sample_hdr10_edid)
    assert edid.manufacturer == "WCS"
    assert edid.monitor_name == "SU13TO"
    assert edid.manufacture_year == 2024
    assert edid.manufacture_week == 4
    assert edid.edid_version == {1, 3}
    assert edid.width_cm == 29
    assert edid.height_cm == 17
    assert edid.extension_count == 1

    assert edid.basic_audio
    assert EDID.basic_audio?(edid)
    assert edid.cec_physical_address == {1, 0, 0, 0}
    assert EDID.format_cec_address(edid.cec_physical_address) == "1.0.0.0"

    assert edid.hdmi_forum.max_tmds_mhz == 630
    assert edid.hdmi_forum.scdc_present
    assert edid.hdmi_forum.dc_420_10bit

    assert edid.colorimetry.bt2020_rgb
    assert edid.colorimetry.bt2020_ycc

    assert edid.hdr.sdr
    assert edid.hdr.hdr10
    assert EDID.hdr10?(edid)
    refute edid.hdr.hlg
    refute EDID.hlg?(edid)
    assert edid.hdr.static_metadata_type1
    assert edid.hdr.max_luminance == 105
    assert edid.hdr.max_frame_avg_luminance == 105
    assert edid.hdr.min_luminance == 79
    assert EDID.luminance_nits(105) == 486.1
    assert EDID.luminance_nits(0) == nil
    assert inspect(edid) =~ "#Phosphor.EDID<WCS \"SU13TO\" HDR10 cec=1.0.0.0>"
  end

  test "formats CEC physical addresses in lowercase hex" do
    assert EDID.format_cec_address({10, 11, 12, 15}) == "a.b.c.f"
    assert EDID.format_cec_address(nil) == nil
  end

  test "rejects short, oversized, invalid-header, and bad-checksum EDID data" do
    assert EDID.parse(<<1, 2, 3>>) == {:error, :invalid_edid_length}
    assert EDID.parse(:binary.copy(<<0>>, 128 * 257)) == {:error, :invalid_edid_length}
    assert EDID.parse(<<0::size(128 * 8)>>) == {:error, :invalid_edid_header}

    <<head::binary-size(127), last::unsigned-8, rest::binary>> = @sample_hdr10_edid
    bad_chk = <<head::binary, Bitwise.bxor(last, 1)::unsigned-8, rest::binary>>
    assert EDID.parse(bad_chk) == {:error, :invalid_edid_checksum}
  end

  test "sanitizes non-ASCII / escape bytes in monitor name descriptors" do
    <<prefix::binary-size(95), _old_name::binary-size(13), suffix::binary-size(19),
      _chk::unsigned-8, ext::binary>> = @sample_hdr10_edid

    dirty_name = <<0x1B, "[", "3", "1", "m", "T", "V", 0xFF, 0x00, 0x0A, " ", " ", " ">>
    body127 = <<prefix::binary, dirty_name::binary, suffix::binary>>
    sum = for <<b <- body127>>, reduce: 0, do: (acc -> acc + b)
    chk = rem(256 - rem(sum, 256), 256)
    rebuilt = <<body127::binary, chk::unsigned-8, ext::binary>>

    assert {:ok, edid} = EDID.parse(rebuilt)
    assert String.valid?(edid.monitor_name)
    refute String.contains?(edid.monitor_name, <<0x1B>>)
    assert edid.monitor_name == "[31mTV"
  end
end
