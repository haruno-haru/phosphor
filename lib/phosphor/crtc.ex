defmodule Phosphor.CRTC do
  @moduledoc """
  Represents a Linux DRM KMS CRTC scanout pipeline.
  """

  alias Phosphor.{Mode, Property}

  defstruct [
    :id,
    :index,
    :fb_id,
    :x,
    :y,
    :gamma_size,
    :mode_valid,
    :mode,
    properties: %{}
  ]

  @type t :: %__MODULE__{
          id: pos_integer(),
          index: non_neg_integer(),
          fb_id: non_neg_integer(),
          x: non_neg_integer(),
          y: non_neg_integer(),
          gamma_size: non_neg_integer(),
          mode_valid: boolean(),
          mode: Mode.t() | nil,
          properties: %{optional(String.t()) => Property.t()}
        }

  @doc """
  Returns `true` if the CRTC `ACTIVE` property is non-zero.
  """
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{properties: props}) do
    case Map.get(props, "ACTIVE") do
      %Property{value: v} when is_integer(v) -> v != 0
      _ -> false
    end
  end
end
