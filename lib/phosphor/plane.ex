defmodule Phosphor.Plane do
  @moduledoc """
  Represents a Linux DRM KMS plane (`:primary`, `:overlay`, or `:cursor`).
  """

  alias Phosphor.Property

  @type plane_type :: :primary | :overlay | :cursor | :unknown

  defstruct [
    :id,
    :type,
    :crtc_id,
    :fb_id,
    :possible_crtcs,
    :gamma_size,
    formats: [],
    properties: %{}
  ]

  @type t :: %__MODULE__{
          id: pos_integer(),
          type: plane_type(),
          crtc_id: non_neg_integer(),
          fb_id: non_neg_integer(),
          possible_crtcs: non_neg_integer(),
          gamma_size: non_neg_integer(),
          formats: [String.t()],
          properties: %{optional(String.t()) => Property.t()}
        }

  @doc false
  @spec decode_type(%{optional(String.t()) => Property.t()}) :: plane_type()
  def decode_type(props) do
    case Map.get(props, "type") do
      %Property{value: 0} -> :overlay
      %Property{value: 1} -> :primary
      %Property{value: 2} -> :cursor
      _ -> :unknown
    end
  end

  @doc """
  Returns `true` if the plane supports the given FourCC pixel format string (e.g. `"XR24"`, `"AR30"`).
  """
  @spec supports_format?(t(), String.t()) :: boolean()
  def supports_format?(%__MODULE__{formats: formats}, fourcc) when is_binary(fourcc) do
    fourcc in formats
  end
end
