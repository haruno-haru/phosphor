defmodule Phosphor.EDID do
  @moduledoc """
  Pure-Elixir EDID 1.3/1.4 and CTA-861 extension block parser.

  Extracts monitor identification, physical dimensions, HDMI VSDB (CEC physical
  address), HDMI Forum VSDB (max TMDS / SCDC / deep color), BT.2020 colorimetry,
  and CTA-861.3 HDR Static Metadata (HDR10 / HLG) capabilities.
  """

  import Bitwise

  @edid_header <<0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00>>
  @max_extensions 255
  @max_edid_bytes 128 * (1 + @max_extensions)

  defstruct [
    :manufacturer,
    :product_code,
    :serial_number,
    :manufacture_week,
    :manufacture_year,
    :edid_version,
    :width_cm,
    :height_cm,
    :monitor_name,
    :extension_count,
    basic_audio: false,
    cec_physical_address: nil,
    hdmi_forum: nil,
    colorimetry: %{},
    hdr: %{
      sdr: false,
      traditional_hdr: false,
      hdr10: false,
      hlg: false,
      static_metadata_type1: false,
      max_luminance: nil,
      max_frame_avg_luminance: nil,
      min_luminance: nil
    }
  ]

  @type t :: %__MODULE__{
          manufacturer: String.t(),
          product_code: non_neg_integer(),
          serial_number: non_neg_integer(),
          manufacture_week: non_neg_integer(),
          manufacture_year: non_neg_integer(),
          edid_version: {non_neg_integer(), non_neg_integer()},
          width_cm: non_neg_integer(),
          height_cm: non_neg_integer(),
          monitor_name: String.t() | nil,
          extension_count: non_neg_integer(),
          basic_audio: boolean(),
          cec_physical_address: {0..15, 0..15, 0..15, 0..15} | nil,
          hdmi_forum: map() | nil,
          colorimetry: map(),
          hdr: map()
        }

  @doc """
  Parses raw EDID binary data (128-byte base block plus up to `extension_count` 128-byte extensions).
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, atom()}
  def parse(bin) when is_binary(bin) and byte_size(bin) > @max_edid_bytes do
    {:error, :invalid_edid_length}
  end

  def parse(bin) when is_binary(bin) and byte_size(bin) >= 128 do
    <<base::binary-size(128), rest::binary>> = bin

    with :ok <- verify_header(base),
         :ok <- verify_checksum(base) do
      <<
        _header::binary-size(8),
        mfg_be::big-unsigned-16,
        prod_code::little-unsigned-16,
        serial::little-unsigned-32,
        week::unsigned-8,
        year_off::unsigned-8,
        ver_major::unsigned-8,
        ver_minor::unsigned-8,
        _input_def::unsigned-8,
        width_cm::unsigned-8,
        height_cm::unsigned-8,
        _rest_header::binary-size(31),
        desc_block::binary-size(72),
        ext_count::unsigned-8,
        _chk::unsigned-8
      >> = base

      edid = %__MODULE__{
        manufacturer: decode_pnp_id(mfg_be),
        product_code: prod_code,
        serial_number: serial,
        manufacture_week: week,
        manufacture_year: 1990 + year_off,
        edid_version: {ver_major, ver_minor},
        width_cm: width_cm,
        height_cm: height_cm,
        monitor_name: extract_monitor_name(desc_block),
        extension_count: ext_count
      }

      {:ok, parse_extensions(rest, min(ext_count, @max_extensions), edid)}
    end
  end

  def parse(_), do: {:error, :invalid_edid_length}

  @doc """
  Returns `true` if the parsed EDID advertises HDR10 (SMPTE ST 2084).
  """
  @spec hdr10?(t()) :: boolean()
  def hdr10?(%__MODULE__{hdr: %{hdr10: true}}), do: true
  def hdr10?(_), do: false

  @doc """
  Returns `true` if the parsed EDID advertises HLG.
  """
  @spec hlg?(t()) :: boolean()
  def hlg?(%__MODULE__{hdr: %{hlg: true}}), do: true
  def hlg?(_), do: false

  @doc """
  Returns `true` if the parsed EDID advertises CTA-861 basic audio support.
  """
  @spec basic_audio?(t()) :: boolean()
  def basic_audio?(%__MODULE__{basic_audio: true}), do: true
  def basic_audio?(_), do: false

  @doc """
  Converts a CTA-861.3 encoded luminance byte (`max_luminance` or `max_frame_avg_luminance`)
  into cd/m^2 (`nits`) using `50 * 2^(code / 32)`. Returns `nil` for `0` or `nil`.
  """
  @spec luminance_nits(non_neg_integer() | nil) :: float() | nil
  def luminance_nits(nil), do: nil
  def luminance_nits(0), do: nil

  def luminance_nits(code) when is_integer(code) and code > 0 and code <= 255 do
    Float.round(50.0 * :math.pow(2.0, code / 32.0), 1)
  end

  @doc """
  Formats a parsed HDMI CEC physical address tuple as lowercase hexadecimal `"a.b.c.d"`.
  """
  @spec format_cec_address({0..15, 0..15, 0..15, 0..15} | nil) :: String.t() | nil
  def format_cec_address(nil), do: nil

  def format_cec_address({a, b, c, d})
      when a in 0..15 and b in 0..15 and c in 0..15 and d in 0..15 do
    [a, b, c, d]
    |> Enum.map(&Integer.to_string(&1, 16))
    |> Enum.join(".")
    |> String.downcase()
  end

  defp verify_header(<<@edid_header, _::binary>>), do: :ok
  defp verify_header(_), do: {:error, :invalid_edid_header}

  defp verify_checksum(block) when byte_size(block) == 128 do
    sum =
      for <<b <- block>>, reduce: 0 do
        acc -> acc + b
      end

    if rem(sum, 256) == 0, do: :ok, else: {:error, :invalid_edid_checksum}
  end

  defp decode_pnp_id(mfg_be) do
    c1 = decode_pnp_char(mfg_be >>> 10 &&& 0x1F)
    c2 = decode_pnp_char(mfg_be >>> 5 &&& 0x1F)
    c3 = decode_pnp_char(mfg_be &&& 0x1F)
    <<c1, c2, c3>>
  end

  defp decode_pnp_char(v) when v in 1..26, do: v + ?@
  defp decode_pnp_char(_), do: ??

  defp extract_monitor_name(desc_block) do
    0..3
    |> Enum.find_value(fn idx ->
      case binary_part(desc_block, idx * 18, 18) do
        <<0x00, 0x00, 0x00, 0xFC, 0x00, payload::binary-size(13)>> ->
          payload
          |> :binary.split(<<0x0A>>)
          |> List.first()
          |> sanitize_ascii()
          |> case do
            "" -> nil
            name -> name
          end

        _ ->
          nil
      end
    end)
  end

  defp sanitize_ascii(bin) do
    bin
    |> :binary.bin_to_list()
    |> Enum.filter(&(&1 >= 0x20 and &1 <= 0x7E))
    |> :binary.list_to_bin()
    |> String.trim()
  end

  defp parse_extensions(_rest, 0, edid), do: edid

  defp parse_extensions(<<ext::binary-size(128), rest::binary>>, remaining, edid)
       when remaining > 0 do
    edid =
      case verify_checksum(ext) do
        :ok -> parse_extension_block(ext, edid)
        {:error, _} -> edid
      end

    parse_extensions(rest, remaining - 1, edid)
  end

  defp parse_extensions(_, _remaining, edid), do: edid

  # CTA-861 Extension Block (tag 0x02)
  defp parse_extension_block(
         <<0x02, rev::unsigned-8, dtd_offset::unsigned-8, flags::unsigned-8,
           body::binary-size(124)>>,
         edid
       )
       when rev >= 3 and dtd_offset >= 4 and dtd_offset <= 127 do
    basic_audio = (flags &&& 0x40) != 0
    dbc_len = dtd_offset - 4
    <<dbc::binary-size(^dbc_len), _::binary>> = body

    edid = %{edid | basic_audio: edid.basic_audio or basic_audio}
    parse_cta_data_blocks(dbc, edid)
  end

  defp parse_extension_block(_, edid), do: edid

  defp parse_cta_data_blocks(<<header::unsigned-8, rest::binary>>, edid) do
    tag = header >>> 5 &&& 0x07
    len = header &&& 0x1F

    if byte_size(rest) >= len do
      <<payload::binary-size(^len), tail::binary>> = rest
      edid = parse_cta_block(tag, payload, edid)
      parse_cta_data_blocks(tail, edid)
    else
      edid
    end
  end

  defp parse_cta_data_blocks(<<>>, edid), do: edid

  # Vendor-Specific Data Block (tag 3)
  # HDMI 1.4 Licensing VSDB (OUI 00-0C-03)
  defp parse_cta_block(3, <<0x03, 0x0C, 0x00, ab::unsigned-8, cd::unsigned-8, _::binary>>, edid) do
    a = ab >>> 4 &&& 0x0F
    b = ab &&& 0x0F
    c = cd >>> 4 &&& 0x0F
    d = cd &&& 0x0F
    %{edid | cec_physical_address: {a, b, c, d}}
  end

  # HDMI Forum VSDB (OUI C4-5D-D8)
  defp parse_cta_block(
         3,
         <<0xD8, 0x5D, 0xC4, version::unsigned-8, max_tmds::unsigned-8, flags1::unsigned-8,
           dc_flags::unsigned-8, _::binary>>,
         edid
       ) do
    hf = %{
      version: version,
      max_tmds_mhz: max_tmds * 5,
      scdc_present: (flags1 &&& 0x80) != 0,
      rr_capable: (flags1 &&& 0x40) != 0,
      lte_340_scramble: (flags1 &&& 0x08) != 0,
      dc_420_10bit: (dc_flags &&& 0x01) != 0,
      dc_420_12bit: (dc_flags &&& 0x02) != 0,
      dc_420_16bit: (dc_flags &&& 0x04) != 0
    }

    %{edid | hdmi_forum: hf}
  end

  # Extended Tag Block (tag 7)
  # Colorimetry Data Block (ext tag 0x05)
  defp parse_cta_block(7, <<0x05, c1::unsigned-8, c2::unsigned-8, _::binary>>, edid) do
    colorimetry = %{
      xvycc601: (c1 &&& 0x01) != 0,
      xvycc709: (c1 &&& 0x02) != 0,
      sycc601: (c1 &&& 0x04) != 0,
      op_ycc601: (c1 &&& 0x08) != 0,
      op_rgb: (c1 &&& 0x10) != 0,
      bt2020_cycc: (c1 &&& 0x20) != 0,
      bt2020_ycc: (c1 &&& 0x40) != 0,
      bt2020_rgb: (c1 &&& 0x80) != 0,
      dci_p3: (c2 &&& 0x80) != 0
    }

    %{edid | colorimetry: colorimetry}
  end

  # HDR Static Metadata Data Block (ext tag 0x06)
  defp parse_cta_block(7, <<0x06, eotf::unsigned-8, sm::unsigned-8, rest::binary>>, edid) do
    {max_lum, max_fall, min_lum} =
      case rest do
        <<a::unsigned-8, b::unsigned-8, c::unsigned-8, _::binary>> -> {a, b, c}
        <<a::unsigned-8, b::unsigned-8>> -> {a, b, nil}
        <<a::unsigned-8>> -> {a, nil, nil}
        _ -> {nil, nil, nil}
      end

    hdr = %{
      sdr: (eotf &&& 0x01) != 0,
      traditional_hdr: (eotf &&& 0x02) != 0,
      hdr10: (eotf &&& 0x04) != 0,
      hlg: (eotf &&& 0x08) != 0,
      static_metadata_type1: (sm &&& 0x01) != 0,
      max_luminance: max_lum,
      max_frame_avg_luminance: max_fall,
      min_luminance: min_lum
    }

    %{edid | hdr: hdr}
  end

  defp parse_cta_block(_tag, _payload, edid), do: edid

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.EDID{} = edid, _opts) do
      hdr_tags =
        []
        |> then(&if(edid.hdr.hlg, do: ["HLG" | &1], else: &1))
        |> then(&if(edid.hdr.hdr10, do: ["HDR10" | &1], else: &1))

      hdr_str = if hdr_tags == [], do: "", else: " #{Enum.join(hdr_tags, "/")}"

      cec_str =
        if edid.cec_physical_address,
          do: " cec=#{Phosphor.EDID.format_cec_address(edid.cec_physical_address)}",
          else: ""

      name_str = if edid.monitor_name, do: " #{Kernel.inspect(edid.monitor_name)}", else: ""

      concat(["#Phosphor.EDID<", edid.manufacturer, name_str, hdr_str, cec_str, ">"])
    end
  end
end
