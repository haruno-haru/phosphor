defmodule Phosphor.FourCCTest do
  use ExUnit.Case, async: true
  doctest Phosphor.FourCC

  alias Phosphor.FourCC

  test "encodes and decodes common 8-bit and 10-bit DRM formats" do
    for fmt <- ["XR24", "AR24", "XB24", "AR30", "XR30", "RG16", "NV12", "P010"] do
      code = FourCC.encode(fmt)
      assert is_integer(code)
      assert FourCC.decode(code) == fmt
      assert FourCC.encode(code) == code
    end
  end

  test "returns bpp for dumb buffer formats and error for planar formats" do
    assert FourCC.bpp("XR24") == {:ok, 32}
    assert FourCC.bpp("AR30") == {:ok, 32}
    assert FourCC.bpp("RG24") == {:ok, 24}
    assert FourCC.bpp("RG16") == {:ok, 16}
    assert FourCC.bpp(FourCC.encode("AR24")) == {:ok, 32}
    assert FourCC.bpp("NV12") == {:error, :unknown_format}
  end

  test "packs 8-bit XRGB8888 and 10-bit ARGB2101010 pixels accurately" do
    assert FourCC.pack_xrgb8888(0xFF, 0x80, 0x01) == 0xFFFF8001
    assert FourCC.pack_xrgb8888(0x10, 0x20, 0x30, 0x40) == 0x40102030
    assert FourCC.pack_argb2101010(1023, 0, 0) == 0xFFF00000
    assert FourCC.pack_argb2101010(0, 1023, 0) == 0xC00FFC00
    assert FourCC.pack_argb2101010(0, 0, 1023) == 0xC00003FF
  end
end
