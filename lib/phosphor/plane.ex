defmodule Phosphor.Plane do
  @moduledoc """
  Represents a Linux DRM KMS plane (`:primary`, `:overlay`, or `:cursor`).
  """

  alias Phosphor.{FourCC, Property}

  @type plane_type :: :primary | :overlay | :cursor | :unknown

  @enforce_keys [:id, :type]
  defstruct [
    :id,
    :type,
    crtc_id: nil,
    fb_id: nil,
    possible_crtcs: 0,
    gamma_size: 0,
    formats: [],
    properties: %{}
  ]

  @type t :: %__MODULE__{
          id: pos_integer(),
          type: plane_type(),
          crtc_id: pos_integer() | nil,
          fb_id: pos_integer() | nil,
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
  Returns `true` if the plane supports the given FourCC pixel format string or integer code.
  """
  @spec supports_format?(t(), String.t() | non_neg_integer()) :: boolean()
  def supports_format?(%__MODULE__{formats: formats}, fourcc) when is_binary(fourcc) do
    fourcc in formats
  end

  def supports_format?(%__MODULE__{formats: formats}, code)
      when is_integer(code) and code >= 0 and code <= 0xFFFFFFFF do
    FourCC.decode(code) in formats
  end

  def supports_format?(%__MODULE__{}, _other), do: false

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Plane{id: id, type: type, crtc_id: crtc_id, formats: fmts}, _opts) do
      concat([
        "#Phosphor.Plane<",
        to_string(id),
        " ",
        to_string(type),
        " crtc=",
        Kernel.inspect(crtc_id),
        " formats=",
        to_string(length(fmts)),
        ">"
      ])
    end
  end
end
