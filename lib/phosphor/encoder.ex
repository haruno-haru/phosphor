defmodule Phosphor.Encoder do
  @moduledoc """
  Represents a Linux DRM KMS encoder linking a CRTC to one or more connectors.
  """

  @enforce_keys [:id, :type]
  defstruct [:id, :type, crtc_id: nil, possible_crtcs: 0, possible_clones: 0]

  @type t :: %__MODULE__{
          id: pos_integer(),
          type: non_neg_integer(),
          crtc_id: pos_integer() | nil,
          possible_crtcs: non_neg_integer(),
          possible_clones: non_neg_integer()
        }

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Encoder{id: id, crtc_id: crtc_id, possible_crtcs: mask}, _opts) do
      concat([
        "#Phosphor.Encoder<",
        to_string(id),
        " crtc=",
        Kernel.inspect(crtc_id),
        " possible_crtcs=0x",
        Integer.to_string(mask, 16),
        ">"
      ])
    end
  end
end
