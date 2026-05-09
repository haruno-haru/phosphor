defmodule Phosphor.FourCC do
  @moduledoc """
  DRM FourCC pixel format encoding, decoding, and bits-per-pixel helpers.
  """

  import Bitwise

  @type code :: non_neg_integer()
  @type name :: String.t()

  @known_bpp %{
    "C8  " => 8,
    "R8  " => 8,
    "RG16" => 16,
    "BG16" => 16,
    "AR15" => 16,
    "XR15" => 16,
    "RG24" => 24,
    "BG24" => 24,
    "XR24" => 32,
    "XB24" => 32,
    "RX24" => 32,
    "BX24" => 32,
    "AR24" => 32,
    "AB24" => 32,
    "RA24" => 32,
    "BA24" => 32,
    "XR30" => 32,
    "XB30" => 32,
    "RX30" => 32,
    "BX30" => 32,
    "AR30" => 32,
    "AB30" => 32,
    "RA30" => 32,
    "BA30" => 32
  }

  @doc """
  Encodes a 4-character FourCC string (or passes through an integer code).

  ## Examples

      iex> Phosphor.FourCC.encode("XR24")
      0x34325258

      iex> Phosphor.FourCC.encode("AR30")
      0x30335241
  """
  @spec encode(name() | code()) :: code()
  def encode(<<a, b, c, d>>) do
    a ||| b <<< 8 ||| c <<< 16 ||| d <<< 24
  end

  def encode(code) when is_integer(code) and code >= 0 and code <= 0xFFFFFFFF do
    code
  end

  @doc """
  Decodes a 32-bit DRM FourCC integer into a 4-byte ASCII string.

  ## Examples

      iex> Phosphor.FourCC.decode(0x34325258)
      "XR24"
  """
  @spec decode(code()) :: name()
  def decode(code) when is_integer(code) and code >= 0 and code <= 0xFFFFFFFF do
    <<code &&& 0xFF, code >>> 8 &&& 0xFF, code >>> 16 &&& 0xFF, code >>> 24 &&& 0xFF>>
  end

  @doc """
  Returns the bits-per-pixel for dumb buffer allocation of common single-plane formats.
  """
  @spec bpp(name() | code()) :: {:ok, pos_integer()} | {:error, :unknown_format}
  def bpp(format) when is_integer(format), do: bpp(decode(format))

  def bpp(format) when is_binary(format) do
    case Map.fetch(@known_bpp, format) do
      {:ok, bits} -> {:ok, bits}
      :error -> {:error, :unknown_format}
    end
  end

  @doc """
  Packs an 8-bit sRGB/XRGB8888 pixel value for `XR24` or `AR24`.
  """
  @spec pack_xrgb8888(0..255, 0..255, 0..255, 0..255) :: non_neg_integer()
  def pack_xrgb8888(r, g, b, a \\ 255) do
    (a &&& 0xFF) <<< 24 ||| (r &&& 0xFF) <<< 16 ||| (g &&& 0xFF) <<< 8 ||| (b &&& 0xFF)
  end

  @doc """
  Packs a 10-bit per channel ARGB2101010 pixel value for `AR30` or `XR30`.
  """
  @spec pack_argb2101010(0..1023, 0..1023, 0..1023, 0..3) :: non_neg_integer()
  def pack_argb2101010(r10, g10, b10, a2 \\ 3) do
    (a2 &&& 0x3) <<< 30 ||| (r10 &&& 0x3FF) <<< 20 ||| (g10 &&& 0x3FF) <<< 10 ||| (b10 &&& 0x3FF)
  end
end
