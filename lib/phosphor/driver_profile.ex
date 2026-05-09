defmodule Phosphor.DriverProfile do
  @moduledoc """
  Behaviour for pluggable KMS driver profiles.

  Mainline Linux DRM drivers expose standard properties such as
  `"HDR_OUTPUT_METADATA"` and `"Colorspace"` (handled by
  `Phosphor.DriverProfile.Standard`). Board or SoC companion packages can
  implement this behaviour to configure driver-specific atomic properties
  (for example vendor HDR dynamic range, pixel format, or plane EOTF properties)
  without modifying `Phosphor`.
  """

  alias Phosphor.{Atomic, Device}

  @type context :: %{
          required(:device) => Device.t(),
          required(:connector_id) => pos_integer(),
          optional(:crtc_id) => pos_integer(),
          optional(:plane_id) => pos_integer(),
          optional(:topology) => Phosphor.Topology.t()
        }

  @doc """
  Returns `true` if this profile applies to the opened DRM driver info.
  """
  @callback matches?(Device.driver_info()) :: boolean()

  @doc """
  Appends driver-appropriate HDR/colorspace atomic property mutations to `atomic`.
  """
  @callback configure_hdr(Atomic.t(), context(), keyword()) ::
              {:ok, Atomic.t()} | {:error, term()}
end
