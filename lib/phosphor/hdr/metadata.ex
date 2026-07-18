defmodule Phosphor.HDR.Metadata do
  @moduledoc """
  Standard Linux KMS `struct hdr_output_metadata` (CTA-861.3 Static Metadata Type 1)
  binary encoder and decoder.

  Produces the exact 32-byte little-endian blob accepted by mainline Linux DRM
  drivers via the `"HDR_OUTPUT_METADATA"` connector property.
  """

  @metadata_type_hdmi_static_type1 0
  @infoframe_static_type1 0

  @eotf_to_code %{
    sdr: 0,
    traditional_hdr: 1,
    smpte_st2084: 2,
    hlg: 3
  }
  @code_to_eotf Map.new(@eotf_to_code, fn {k, v} -> {v, k} end)

  # Standard ITU-R BT.2020 CIE 1931 primaries in 0.00002 units
  @bt2020_primaries [
    {35_400, 14_600},
    {8_500, 39_850},
    {6_550, 2_300}
  ]

  # Standard Rec.709 / sRGB CIE 1931 primaries in 0.00002 units
  @bt709_primaries [
    {32_000, 16_500},
    {15_000, 30_000},
    {7_500, 3_000}
  ]

  # CIE D65 white point (0.3127, 0.3290) in 0.00002 units
  @d65_white_point {15_635, 16_450}

  @type eotf :: :sdr | :traditional_hdr | :smpte_st2084 | :hlg
  @type chromaticity :: {0..65_535, 0..65_535}

  defstruct eotf: :smpte_st2084,
            display_primaries: @bt2020_primaries,
            white_point: @d65_white_point,
            max_display_mastering_luminance: 1_000,
            min_display_mastering_luminance: 50,
            max_cll: 1_000,
            max_fall: 400

  @type t :: %__MODULE__{
          eotf: eotf(),
          display_primaries: [chromaticity()],
          white_point: chromaticity(),
          max_display_mastering_luminance: 0..65_535,
          min_display_mastering_luminance: 0..65_535,
          max_cll: 0..65_535,
          max_fall: 0..65_535
        }

  @doc """
  Builds an HDR10 (SMPTE ST 2084 PQ, BT.2020, D65) metadata struct.

  `min_display_mastering_luminance` uses CTA-861.3 units of `0.0001 cd/m^2`
  (so `50` equals `0.005 nits`), while `max_display_mastering_luminance`, `max_cll`,
  and `max_fall` are in `1 cd/m^2` (`nits`).
  """
  @spec hdr10_bt2020(keyword()) :: t()
  def hdr10_bt2020(opts \\ []) do
    %__MODULE__{
      eotf: :smpte_st2084,
      display_primaries: Keyword.get(opts, :display_primaries, @bt2020_primaries),
      white_point: Keyword.get(opts, :white_point, @d65_white_point),
      max_display_mastering_luminance: Keyword.get(opts, :max_display_mastering_luminance, 1_000),
      min_display_mastering_luminance: Keyword.get(opts, :min_display_mastering_luminance, 50),
      max_cll: Keyword.get(opts, :max_cll, 1_000),
      max_fall: Keyword.get(opts, :max_fall, 400)
    }
  end

  @doc """
  Builds an HLG (BT.2020, D65) metadata struct.
  """
  @spec hlg_bt2020(keyword()) :: t()
  def hlg_bt2020(opts \\ []) do
    %__MODULE__{
      eotf: :hlg,
      display_primaries: Keyword.get(opts, :display_primaries, @bt2020_primaries),
      white_point: Keyword.get(opts, :white_point, @d65_white_point),
      max_display_mastering_luminance: Keyword.get(opts, :max_display_mastering_luminance, 1_000),
      min_display_mastering_luminance: Keyword.get(opts, :min_display_mastering_luminance, 50),
      max_cll: Keyword.get(opts, :max_cll, 0),
      max_fall: Keyword.get(opts, :max_fall, 0)
    }
  end

  @doc """
  Builds an SDR (Rec.709, D65) metadata struct.
  """
  @spec sdr_bt709() :: t()
  def sdr_bt709 do
    %__MODULE__{
      eotf: :sdr,
      display_primaries: @bt709_primaries,
      white_point: @d65_white_point,
      max_display_mastering_luminance: 100,
      min_display_mastering_luminance: 0,
      max_cll: 0,
      max_fall: 0
    }
  end

  @doc """
  Encodes a `%Phosphor.HDR.Metadata{}` into a 32-byte Linux `struct hdr_output_metadata` blob.
  """
  @spec encode(t()) :: {:ok, binary()} | {:error, term()}
  def encode(%__MODULE__{
        eotf: eotf,
        display_primaries: [{p0x, p0y}, {p1x, p1y}, {p2x, p2y}],
        white_point: {wx, wy},
        max_display_mastering_luminance: max_lum,
        min_display_mastering_luminance: min_lum,
        max_cll: max_cll,
        max_fall: max_fall
      }) do
    u16_fields = [p0x, p0y, p1x, p1y, p2x, p2y, wx, wy, max_lum, min_lum, max_cll, max_fall]

    with {:ok, eotf_code} <- fetch_eotf(eotf),
         :ok <- validate_u16_fields(u16_fields) do
      blob = <<
        @metadata_type_hdmi_static_type1::little-unsigned-32,
        eotf_code::unsigned-8,
        @infoframe_static_type1::unsigned-8,
        p0x::little-unsigned-16,
        p0y::little-unsigned-16,
        p1x::little-unsigned-16,
        p1y::little-unsigned-16,
        p2x::little-unsigned-16,
        p2y::little-unsigned-16,
        wx::little-unsigned-16,
        wy::little-unsigned-16,
        max_lum::little-unsigned-16,
        min_lum::little-unsigned-16,
        max_cll::little-unsigned-16,
        max_fall::little-unsigned-16,
        0::little-unsigned-16
      >>

      {:ok, blob}
    end
  end

  def encode(_), do: {:error, :invalid_hdr_metadata}

  @doc """
  Decodes a 30-byte or 32-byte Linux `struct hdr_output_metadata` blob back into `%Phosphor.HDR.Metadata{}`.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, term()}
  def decode(<<
        @metadata_type_hdmi_static_type1::little-unsigned-32,
        eotf_code::unsigned-8,
        @infoframe_static_type1::unsigned-8,
        p0x::little-unsigned-16,
        p0y::little-unsigned-16,
        p1x::little-unsigned-16,
        p1y::little-unsigned-16,
        p2x::little-unsigned-16,
        p2y::little-unsigned-16,
        wx::little-unsigned-16,
        wy::little-unsigned-16,
        max_lum::little-unsigned-16,
        min_lum::little-unsigned-16,
        max_cll::little-unsigned-16,
        max_fall::little-unsigned-16,
        pad::binary
      >>)
      when byte_size(pad) in [0, 2] do
    case Map.fetch(@code_to_eotf, eotf_code) do
      {:ok, eotf} ->
        {:ok,
         %__MODULE__{
           eotf: eotf,
           display_primaries: [{p0x, p0y}, {p1x, p1y}, {p2x, p2y}],
           white_point: {wx, wy},
           max_display_mastering_luminance: max_lum,
           min_display_mastering_luminance: min_lum,
           max_cll: max_cll,
           max_fall: max_fall
         }}

      :error ->
        {:error, {:unknown_eotf_code, eotf_code}}
    end
  end

  def decode(_), do: {:error, :invalid_hdr_blob}

  defp fetch_eotf(eotf) do
    case Map.fetch(@eotf_to_code, eotf) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:invalid_eotf, eotf}}
    end
  end

  defp validate_u16_fields(fields) do
    if Enum.all?(fields, &(is_integer(&1) and &1 >= 0 and &1 <= 0xFFFF)) do
      :ok
    else
      {:error, :invalid_hdr_metadata}
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.HDR.Metadata{eotf: eotf, max_cll: cll, max_fall: fall}, _opts) do
      concat([
        "#Phosphor.HDR.Metadata<",
        to_string(eotf),
        " max_cll=",
        to_string(cll),
        " max_fall=",
        to_string(fall),
        ">"
      ])
    end
  end
end
