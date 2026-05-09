defmodule Phosphor.HDR do
  @moduledoc """
  Standard Linux KMS HDR10 / HLG helpers.

  Uses `Phosphor.HDR.Metadata` together with `Phosphor.DriverProfile` (defaulting
  to `Phosphor.DriverProfile.Standard` for mainline Linux `HDR_OUTPUT_METADATA`
  and `Colorspace` connector properties).
  """

  alias Phosphor.{Atomic, Connector, Device, EDID}
  alias Phosphor.DriverProfile.Standard
  alias Phosphor.HDR.Metadata

  @doc """
  Returns `true` if the connector's parsed EDID advertises HDR10 (SMPTE ST 2084).
  """
  @spec hdr10_capable?(Connector.t()) :: boolean()
  def hdr10_capable?(%Connector{edid: %EDID{hdr: %{hdr10?: true}}}), do: true
  def hdr10_capable?(_), do: false

  @doc """
  Returns `true` if the connector's parsed EDID advertises HLG.
  """
  @spec hlg_capable?(Connector.t()) :: boolean()
  def hlg_capable?(%Connector{edid: %EDID{hdr: %{hlg?: true}}}), do: true
  def hlg_capable?(_), do: false

  @doc """
  Creates a kernel blob for `%Phosphor.HDR.Metadata{}` via `Phosphor.Device.create_blob/2`.
  """
  @spec create_metadata_blob(Device.t(), Metadata.t()) :: {:ok, pos_integer()} | {:error, term()}
  def create_metadata_blob(%Device{} = dev, %Metadata{} = meta) do
    with {:ok, bin} <- Metadata.encode(meta) do
      Device.create_blob(dev, bin)
    end
  end

  @doc """
  Applies HDR configuration to an atomic request using the given `Phosphor.DriverProfile`
  module (default: `Phosphor.DriverProfile.Standard`).
  """
  @spec configure(Atomic.t(), map(), keyword()) :: {:ok, Atomic.t()} | {:error, term()}
  def configure(%Atomic{} = req, context, opts \\ []) when is_map(context) do
    profile = Keyword.get(opts, :profile, Standard)
    profile.configure_hdr(req, context, opts)
  end
end
