defmodule Phosphor.Connector do
  @moduledoc """
  Represents a Linux DRM KMS connector (HDMI, DisplayPort, DSI, eDP, etc.).
  """

  alias Phosphor.{EDID, Mode, Property}

  @connector_types %{
    0 => "Unknown",
    1 => "VGA",
    2 => "DVI-I",
    3 => "DVI-D",
    4 => "DVI-A",
    5 => "Composite",
    6 => "SVIDEO",
    7 => "LVDS",
    8 => "Component",
    9 => "9PinDIN",
    10 => "DP",
    11 => "HDMI-A",
    12 => "HDMI-B",
    13 => "TV",
    14 => "eDP",
    15 => "Virtual",
    16 => "DSI",
    17 => "DPI",
    18 => "Writeback",
    19 => "SPI",
    20 => "USB"
  }

  defstruct [
    :id,
    :name,
    :type,
    :type_name,
    :type_id,
    :status,
    :encoder_id,
    :mm_width,
    :mm_height,
    encoder_ids: [],
    modes: [],
    properties: %{},
    edid_raw: nil,
    edid: nil
  ]

  @type status :: :connected | :disconnected | :unknown

  @type t :: %__MODULE__{
          id: pos_integer(),
          name: String.t(),
          type: non_neg_integer(),
          type_name: String.t(),
          type_id: non_neg_integer(),
          status: status(),
          encoder_id: non_neg_integer(),
          mm_width: non_neg_integer(),
          mm_height: non_neg_integer(),
          encoder_ids: [pos_integer()],
          modes: [Mode.t()],
          properties: %{optional(String.t()) => Property.t()},
          edid_raw: binary() | nil,
          edid: EDID.t() | nil
        }

  @doc false
  @spec type_name(non_neg_integer()) :: String.t()
  def type_name(type), do: Map.get(@connector_types, type, "Unknown")

  @doc false
  @spec decode_status(non_neg_integer()) :: status()
  def decode_status(1), do: :connected
  def decode_status(2), do: :disconnected
  def decode_status(_), do: :unknown

  @doc """
  Returns the current `CRTC_ID` property value attached to this connector, or `0`.
  """
  @spec crtc_id(t()) :: non_neg_integer()
  def crtc_id(%__MODULE__{properties: props}) do
    case Map.get(props, "CRTC_ID") do
      %Property{value: id} when is_integer(id) -> id
      _ -> 0
    end
  end
end
