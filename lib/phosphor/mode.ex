defmodule Phosphor.Mode do
  @moduledoc """
  Linux DRM display mode (`struct drm_mode_modeinfo`) encoding, decoding, and matching.
  """

  import Bitwise

  @drm_mode_flag_interlace 1 <<< 4
  @drm_mode_type_preferred 1 <<< 3
  @mode_name_len 32

  @enforce_keys [
    :clock,
    :hdisplay,
    :hsync_start,
    :hsync_end,
    :htotal,
    :hskew,
    :vdisplay,
    :vsync_start,
    :vsync_end,
    :vtotal,
    :vscan,
    :vrefresh,
    :flags,
    :type,
    :name
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          clock: non_neg_integer(),
          hdisplay: non_neg_integer(),
          hsync_start: non_neg_integer(),
          hsync_end: non_neg_integer(),
          htotal: non_neg_integer(),
          hskew: non_neg_integer(),
          vdisplay: non_neg_integer(),
          vsync_start: non_neg_integer(),
          vsync_end: non_neg_integer(),
          vtotal: non_neg_integer(),
          vscan: non_neg_integer(),
          vrefresh: non_neg_integer(),
          flags: non_neg_integer(),
          type: non_neg_integer(),
          name: String.t()
        }

  @doc """
  Decodes a 68-byte little-endian `struct drm_mode_modeinfo` binary.
  """
  @spec from_blob(binary()) :: {:ok, t()} | {:error, :invalid_mode_blob}
  def from_blob(<<
        clock::little-unsigned-32,
        hdisplay::little-unsigned-16,
        hsync_start::little-unsigned-16,
        hsync_end::little-unsigned-16,
        htotal::little-unsigned-16,
        hskew::little-unsigned-16,
        vdisplay::little-unsigned-16,
        vsync_start::little-unsigned-16,
        vsync_end::little-unsigned-16,
        vtotal::little-unsigned-16,
        vscan::little-unsigned-16,
        vrefresh::little-unsigned-32,
        flags::little-unsigned-32,
        type::little-unsigned-32,
        name_raw::binary-size(@mode_name_len)
      >>) do
    name =
      case :binary.split(name_raw, <<0>>) do
        [prefix | _] -> prefix
        _ -> name_raw
      end

    {:ok,
     %__MODULE__{
       clock: clock,
       hdisplay: hdisplay,
       hsync_start: hsync_start,
       hsync_end: hsync_end,
       htotal: htotal,
       hskew: hskew,
       vdisplay: vdisplay,
       vsync_start: vsync_start,
       vsync_end: vsync_end,
       vtotal: vtotal,
       vscan: vscan,
       vrefresh: vrefresh,
       flags: flags,
       type: type,
       name: name
     }}
  end

  def from_blob(_), do: {:error, :invalid_mode_blob}

  @doc """
  Encodes a `%Phosphor.Mode{}` into a 68-byte `struct drm_mode_modeinfo` binary
  suitable for `Phosphor.Device.create_blob/2` and atomic `MODE_ID` commits.
  """
  @spec to_blob(t()) :: binary()
  def to_blob(%__MODULE__{} = m) do
    name_bytes = binary_part(m.name, 0, min(byte_size(m.name), @mode_name_len - 1))
    pad = @mode_name_len - byte_size(name_bytes)

    <<
      m.clock::little-unsigned-32,
      m.hdisplay::little-unsigned-16,
      m.hsync_start::little-unsigned-16,
      m.hsync_end::little-unsigned-16,
      m.htotal::little-unsigned-16,
      m.hskew::little-unsigned-16,
      m.vdisplay::little-unsigned-16,
      m.vsync_start::little-unsigned-16,
      m.vsync_end::little-unsigned-16,
      m.vtotal::little-unsigned-16,
      m.vscan::little-unsigned-16,
      m.vrefresh::little-unsigned-32,
      m.flags::little-unsigned-32,
      m.type::little-unsigned-32,
      name_bytes::binary,
      0::size(pad * 8)
    >>
  end

  @doc """
  Returns `true` if this mode carries `DRM_MODE_TYPE_PREFERRED`.
  """
  @spec preferred?(t()) :: boolean()
  def preferred?(%__MODULE__{type: type}), do: (type &&& @drm_mode_type_preferred) != 0

  @doc """
  Returns `true` if this mode is interlaced (`DRM_MODE_FLAG_INTERLACE`).
  """
  @spec interlaced?(t()) :: boolean()
  def interlaced?(%__MODULE__{flags: flags}), do: (flags &&& @drm_mode_flag_interlace) != 0

  @doc """
  Computes the exact vertical refresh rate in Hz from pixel clock and totals.
  """
  @spec refresh_hz(t()) :: float()
  def refresh_hz(%__MODULE__{clock: clock, htotal: htotal, vtotal: vtotal} = m)
      when htotal > 0 and vtotal > 0 and clock > 0 do
    base = clock * 1000.0 / (htotal * vtotal)
    rate = if interlaced?(m), do: base * 2.0, else: base
    Float.round(rate, 2)
  end

  def refresh_hz(%__MODULE__{vrefresh: v}), do: v * 1.0

  @doc """
  Finds the best matching mode from a list.

  Accepts:
    * `:preferred` - first mode with `preferred?/1`, falling back to the first mode
    * `{width, height}` - progressive mode with matching dimensions, preferring highest refresh rate (using `preferred?/1` as tie-breaker)
    * `{width, height, target_hz}` - progressive mode matching dimensions within 0.6 Hz of `target_hz`, preferring closest refresh rate
  """
  @spec find(
          [t()],
          :preferred | {pos_integer(), pos_integer()} | {pos_integer(), pos_integer(), number()}
        ) ::
          {:ok, t()} | {:error, :mode_not_found}
  def find([], _selector), do: {:error, :mode_not_found}

  def find(modes, :preferred) do
    case Enum.find(modes, &preferred?/1) || List.first(modes) do
      nil -> {:error, :mode_not_found}
      mode -> {:ok, mode}
    end
  end

  def find(modes, {w, h}) when is_integer(w) and is_integer(h) do
    modes
    |> Enum.filter(&(&1.hdisplay == w and &1.vdisplay == h and not interlaced?(&1)))
    |> Enum.sort_by(&{refresh_hz(&1), if(preferred?(&1), do: 1, else: 0)}, :desc)
    |> case do
      [best | _] -> {:ok, best}
      [] -> {:error, :mode_not_found}
    end
  end

  def find(modes, {w, h, hz}) when is_integer(w) and is_integer(h) and is_number(hz) do
    modes
    |> Enum.filter(fn m ->
      m.hdisplay == w and m.vdisplay == h and not interlaced?(m) and
        abs(refresh_hz(m) - hz) <= 0.6
    end)
    |> Enum.sort_by(&{-abs(refresh_hz(&1) - hz), if(preferred?(&1), do: 1, else: 0)}, :desc)
    |> case do
      [best | _] -> {:ok, best}
      [] -> {:error, :mode_not_found}
    end
  end

  @doc """
  Formats a `%Phosphor.Mode{}` as `"3840x2160@60.0Hz"` (or `"1920x1080i@60.0Hz"`).
  """
  @spec format(t()) :: String.t()
  def format(%__MODULE__{hdisplay: w, vdisplay: h} = mode) do
    suffix = if interlaced?(mode), do: "i", else: ""
    "#{w}x#{h}#{suffix}@#{refresh_hz(mode)}Hz"
  end

  defimpl String.Chars do
    def to_string(%Phosphor.Mode{} = mode), do: Phosphor.Mode.format(mode)
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Mode{} = mode, _opts) do
      pref = if Phosphor.Mode.preferred?(mode), do: " preferred", else: ""
      concat(["#Phosphor.Mode<", Phosphor.Mode.format(mode), pref, ">"])
    end
  end
end
