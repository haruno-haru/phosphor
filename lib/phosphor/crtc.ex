defmodule Phosphor.CRTC do
  @moduledoc """
  Represents a Linux DRM KMS CRTC scanout pipeline.
  """

  alias Phosphor.{Mode, Property}

  @enforce_keys [:id, :index]
  defstruct [
    :id,
    :index,
    fb_id: nil,
    x: 0,
    y: 0,
    gamma_size: 0,
    mode_valid: false,
    mode: nil,
    properties: %{}
  ]

  @type t :: %__MODULE__{
          id: pos_integer(),
          index: non_neg_integer(),
          fb_id: pos_integer() | nil,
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

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.CRTC{id: id, index: idx, fb_id: fb_id, mode: mode} = crtc, _opts) do
      active = if Phosphor.CRTC.active?(crtc), do: "active", else: "inactive"
      mode_str = if mode, do: " #{Phosphor.Mode.format(mode)}", else: ""
      fb_str = if fb_id, do: " fb=#{fb_id}", else: ""

      concat([
        "#Phosphor.CRTC<",
        to_string(id),
        " idx=",
        to_string(idx),
        " ",
        active,
        mode_str,
        fb_str,
        ">"
      ])
    end
  end
end
