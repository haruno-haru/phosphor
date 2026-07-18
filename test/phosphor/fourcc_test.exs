defmodule Phosphor.FourCCTest do
  use ExUnit.Case, async: true
  doctest Phosphor.FourCC

  alias Phosphor.{FourCC, Plane}

  test "parses, encodes, and decodes common 8-bit and 10-bit DRM formats" do
    for fmt <- ["XR24", "AR24", "XB24", "AB24", "AR30", "XR30", "RG16", "C8  ", "NV12", "P010"] do
      assert {:ok, code} = FourCC.parse(fmt)
      assert FourCC.encode(fmt) == code
      assert FourCC.decode(code) == fmt
      assert FourCC.parse(code) == {:ok, code}
    end

    assert FourCC.parse("BAD") == {:error, :invalid_fourcc}
    assert FourCC.parse(-1) == {:error, :invalid_fourcc}
    assert FourCC.parse(0x1_0000_0000) == {:error, :invalid_fourcc}
    assert_raise ArgumentError, fn -> FourCC.encode("BAD") end
  end

  test "returns bpp for dumb buffer formats and error for planar formats" do
    assert FourCC.bpp("C8  ") == {:ok, 8}
    assert FourCC.bpp("XR24") == {:ok, 32}
    assert FourCC.bpp("AR30") == {:ok, 32}
    assert FourCC.bpp("RG24") == {:ok, 24}
    assert FourCC.bpp("RG16") == {:ok, 16}
    assert FourCC.bpp(FourCC.encode("AR24")) == {:ok, 32}
    assert FourCC.bpp("NV12") == {:error, :unknown_format}
  end

  test "packs 8-bit, 10-bit, and RGB565 pixels accurately" do
    assert FourCC.pack_xrgb8888(0xFF, 0x80, 0x01) == 0xFFFF8001
    assert FourCC.pack_xrgb8888(0x10, 0x20, 0x30, 0x40) == 0x40102030
    assert FourCC.pack_xbgr8888(0x10, 0x20, 0x30, 0x40) == 0x40302010
    assert FourCC.pack_argb2101010(1023, 0, 0) == 0xFFF00000
    assert FourCC.pack_argb2101010(0, 1023, 0) == 0xC00FFC00
    assert FourCC.pack_argb2101010(0, 0, 1023) == 0xC00003FF
    assert FourCC.pack_abgr2101010(1023, 0, 0) == 0xC00003FF
    assert FourCC.pack_rgb565(255, 0, 0) == 0xF800
    assert FourCC.pack_rgb565(0, 255, 0) == 0x07E0
    assert FourCC.pack_rgb565(0, 0, 255) == 0x001F
  end

  test "Plane.supports_format?/2 accepts both strings and integer codes" do
    plane = %Plane{id: 1, type: :primary, formats: ["XR24", "AR30"]}
    assert Plane.supports_format?(plane, "AR30")
    assert Plane.supports_format?(plane, FourCC.encode("AR30"))
    refute Plane.supports_format?(plane, "NV12")
    refute Plane.supports_format?(plane, :invalid)
  end
end
