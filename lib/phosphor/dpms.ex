defmodule Phosphor.DPMS do
  @moduledoc """
  Display power management helpers via atomic CRTC `ACTIVE` toggling.
  """

  alias Phosphor.{Atomic, Device, Topology}

  @doc """
  Sets a CRTC active (`:on`) or inactive (`:off`) using an atomic modeset commit.

  On HDMI and DisplayPort sinks, setting a CRTC `:off` blanks video output and
  allows compliant monitors to enter low-power standby.
  """
  @spec set_crtc_power(Device.t(), pos_integer(), :on | :off, keyword()) :: :ok | {:error, term()}
  def set_crtc_power(%Device{} = dev, crtc_id, state, opts \\ [])
      when state in [:on, :off] do
    active = state == :on

    Atomic.new()
    |> Atomic.set_crtc(crtc_id, active: active)
    |> Atomic.commit(dev, Keyword.merge([allow_modeset: true], opts))
  end

  @doc """
  Sets the `"DPMS"` connector property (`"On"`, `"Standby"`, `"Suspend"`, `"Off"`)
  when supported by the driver.
  """
  @spec set_connector_dpms(Device.t(), pos_integer(), :on | :standby | :suspend | :off, keyword()) ::
          :ok | {:error, term()}
  def set_connector_dpms(%Device{} = dev, connector_id, state, opts \\ [])
      when state in [:on, :standby, :suspend, :off] do
    enum_name =
      case state do
        :on -> "On"
        :standby -> "Standby"
        :suspend -> "Suspend"
        :off -> "Off"
      end

    topo = Keyword.get(opts, :topology)

    with {:ok, topo} <- if(topo, do: {:ok, topo}, else: Topology.inspect(dev, probe: false)),
         {:ok, _} <- Topology.get_property(topo, connector_id, "DPMS") do
      Atomic.new()
      |> Atomic.set_property(connector_id, "DPMS", enum_name)
      |> Atomic.commit(dev, Keyword.merge([topology: topo, allow_modeset: true], opts))
    end
  end
end
