defmodule Phosphor.DPMS do
  @moduledoc """
  Display power management helpers via atomic CRTC `ACTIVE` toggling and connector `"DPMS"`.
  """

  alias Phosphor.{Atomic, Connector, CRTC, Device, Topology}

  @doc """
  Sets a CRTC active (`:on`) or inactive (`:off`) using an atomic modeset commit.

  Accepts either a `%Phosphor.CRTC{}` struct or a CRTC ID.
  """
  @spec set_crtc_power(Device.t(), CRTC.t() | pos_integer(), :on | :off, keyword()) ::
          :ok | {:error, term()}
  def set_crtc_power(%Device{} = dev, crtc, state, opts \\ [])
      when state in [:on, :off] do
    active = state == :on

    Atomic.new()
    |> Atomic.set_crtc(crtc, active: active)
    |> Atomic.commit(dev, Keyword.put_new(opts, :allow_modeset, true))
  end

  @doc """
  Sets the `"DPMS"` connector property (`"On"`, `"Standby"`, `"Suspend"`, `"Off"`)
  when supported by the driver.

  Accepts either a `%Phosphor.Connector{}` struct or a connector ID.
  """
  @spec set_connector_dpms(
          Device.t(),
          Connector.t() | pos_integer(),
          :on | :standby | :suspend | :off,
          keyword()
        ) :: :ok | {:error, term()}
  def set_connector_dpms(%Device{} = dev, connector, state, opts \\ [])
      when state in [:on, :standby, :suspend, :off] do
    conn_id =
      case connector do
        %Connector{id: id} -> id
        id when is_integer(id) and id > 0 -> id
      end

    enum_name =
      case state do
        :on -> "On"
        :standby -> "Standby"
        :suspend -> "Suspend"
        :off -> "Off"
      end

    prop_source_res =
      case Keyword.get(opts, :topology) do
        %Topology{} = topo -> {:ok, topo}
        nil when map_size(dev.properties) > 0 -> {:ok, dev.properties}
        nil -> Topology.fetch_property_cache(dev)
      end

    with {:ok, prop_source} <- prop_source_res,
         {:ok, _} <- Topology.get_property(prop_source, conn_id, "DPMS") do
      commit_opts =
        opts
        |> Keyword.put(:topology, prop_source)
        |> Keyword.put_new(:allow_modeset, true)

      Atomic.new()
      |> Atomic.set_property(conn_id, "DPMS", enum_name)
      |> Atomic.commit(dev, commit_opts)
    end
  end
end
