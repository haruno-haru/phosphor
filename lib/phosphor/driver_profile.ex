defmodule Phosphor.DriverProfile do
  @moduledoc """
  Behaviour for pluggable KMS driver profiles.

  Mainline Linux DRM drivers expose standard properties such as
  `"HDR_OUTPUT_METADATA"` and `"Colorspace"` (handled by
  `Phosphor.DriverProfile.Standard`). Board or SoC companion packages can
  implement this behaviour to configure driver-specific atomic properties
  (for example vendor HDR dynamic range, pixel format, or plane EOTF properties)
  without modifying `Phosphor`.

  Profiles can be passed directly to `Phosphor.HDR.configure/3` via `:profile` /
  `:profiles`, or registered globally via application config:

      config :phosphor, driver_profiles: [MyBoard.HDRProfile]
  """

  alias Phosphor.{Atomic, Connector, CRTC, Device, Plane, Topology}
  alias Phosphor.DriverProfile.Standard

  @type context :: %{
          optional(:device) => Device.t(),
          optional(:connector) => Connector.t(),
          optional(:connector_id) => pos_integer(),
          optional(:crtc) => CRTC.t(),
          optional(:crtc_id) => pos_integer(),
          optional(:plane) => Plane.t(),
          optional(:plane_id) => pos_integer(),
          optional(:topology) => Topology.t()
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

  @doc """
  Selects the first profile module whose `matches?/1` returns `true` for `driver_info`,
  falling back to `Phosphor.DriverProfile.Standard`.
  """
  @spec select(Device.driver_info() | Device.t(), [module()] | nil) :: module()
  def select(driver_or_dev, profiles \\ nil)

  def select(%Device{driver: driver}, profiles), do: select(driver, profiles)

  def select(driver_info, profiles) when is_map(driver_info) do
    candidates = profiles || Application.get_env(:phosphor, :driver_profiles, [])

    Enum.find(candidates, Standard, fn mod ->
      is_atom(mod) and Code.ensure_loaded?(mod) and function_exported?(mod, :matches?, 1) and
        mod.matches?(driver_info)
    end)
  end
end
