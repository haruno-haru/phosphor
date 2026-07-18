defmodule Phosphor.HDR.MetadataTest do
  use ExUnit.Case, async: true

  alias Phosphor.HDR.Metadata

  test "encodes and decodes standard 32-byte Linux hdr_output_metadata blob" do
    meta =
      Metadata.hdr10_bt2020(
        max_display_mastering_luminance: 1000,
        min_display_mastering_luminance: 50,
        max_cll: 800,
        max_fall: 300
      )

    assert {:ok, bin} = Metadata.encode(meta)
    assert byte_size(bin) == 32

    assert <<0::little-32, 2::8, 0::8, _::binary>> = bin
    assert {:ok, ^meta} = Metadata.decode(bin)
    assert {:ok, ^meta} = Metadata.decode(binary_part(bin, 0, 30))
    assert inspect(meta) =~ "#Phosphor.HDR.Metadata<smpte_st2084 max_cll=800 max_fall=300>"
  end

  test "supports HLG and SDR presets" do
    hlg = Metadata.hlg_bt2020()
    assert {:ok, hlg_bin} = Metadata.encode(hlg)
    assert {:ok, ^hlg} = Metadata.decode(hlg_bin)

    sdr = Metadata.sdr_bt709()
    assert {:ok, sdr_bin} = Metadata.encode(sdr)
    assert {:ok, ^sdr} = Metadata.decode(sdr_bin)
  end

  test "rejects invalid EOTF, out-of-range uint16 fields, and trailing garbage blobs" do
    assert {:error, {:invalid_eotf, :nonexistent}} =
             Metadata.encode(%Metadata{eotf: :nonexistent})

    assert {:error, :invalid_hdr_metadata} = Metadata.encode(%Metadata{max_cll: 70_000})
    assert {:error, :invalid_hdr_metadata} = Metadata.encode(%Metadata{max_fall: -1})
    assert {:error, :invalid_hdr_blob} = Metadata.decode(<<1, 2, 3>>)

    {:ok, valid_bin} = Metadata.encode(Metadata.hdr10_bt2020())
    assert {:error, :invalid_hdr_blob} = Metadata.decode(valid_bin <> <<0>>)
  end
end
