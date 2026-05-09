defmodule Phosphor.Encoder do
  @moduledoc """
  Represents a Linux DRM KMS encoder linking a CRTC to one or more connectors.
  """

  defstruct [:id, :type, :crtc_id, :possible_crtcs, :possible_clones]

  @type t :: %__MODULE__{
          id: pos_integer(),
          type: non_neg_integer(),
          crtc_id: non_neg_integer(),
          possible_crtcs: non_neg_integer(),
          possible_clones: non_neg_integer()
        }
end
