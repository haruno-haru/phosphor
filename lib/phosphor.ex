defmodule Phosphor do
  @moduledoc """
  Linux DRM/KMS atomic modesetting, DMA-BUF scanout, EDID, and HDR10 library for Elixir.

  `Phosphor` talks directly to the Linux kernel DRM UAPI (`ioctl`, `mmap`, and
  `enif_select`) with zero external C library dependencies and zero Nerves
  coupling, so the same code runs on Nerves targets and standard Linux
  distributions alike.

  ## Quick Start

      {:ok, dev} = Phosphor.open("/dev/dri/card0")
      {:ok, topo} = Phosphor.topology(dev)
      {:ok, %{connector: conn, crtc: crtc, plane: plane}} = Phosphor.Topology.pick_pipeline(topo)
      {:ok, mode} = Phosphor.Mode.find(conn.modes, :preferred)
      {:ok, buf} = Phosphor.Buffer.create_dumb(dev, mode.hdisplay, mode.vdisplay, fourcc: "XR24")
      :ok = Phosphor.Buffer.fill_smpte(buf)

      {:ok, req} =
        Phosphor.Atomic.new()
        |> Phosphor.Atomic.set_connector(conn.id, crtc_id: crtc.id)
        |> Phosphor.Atomic.set_plane(plane.id, buffer: buf, crtc_id: crtc.id)
        |> Phosphor.Atomic.set_mode(dev, crtc.id, mode)

      :ok = Phosphor.Atomic.commit(req, dev, topology: topo, allow_modeset: true)
  """

  alias Phosphor.{Connector, Device, EDID, Mode, NIF, Topology}

  @doc """
  Returns `true` when the Linux DRM/KMS NIF is loaded and available.
  """
  @spec available?() :: boolean()
  def available?, do: NIF.loaded?()

  @doc """
  Lists available `/dev/dri/card*` device paths sorted numerically.
  """
  @spec cards(String.t()) :: [String.t()]
  def cards(dri_dir \\ "/dev/dri") do
    Path.join(dri_dir, "card*")
    |> Path.wildcard()
    |> Enum.filter(&Regex.match?(~r/\/card\d+$/, &1))
    |> Enum.sort_by(fn path ->
      path |> Path.basename() |> String.trim_leading("card") |> String.to_integer()
    end)
  end

  @doc """
  Opens a DRM card node. Delegates to `Phosphor.Device.open/2`.
  """
  @spec open(String.t(), keyword()) :: {:ok, Device.t()} | {:error, term()}
  def open(path \\ "/dev/dri/card0", opts \\ []), do: Device.open(path, opts)

  @doc """
  Closes a DRM card node. Delegates to `Phosphor.Device.close/1`.
  """
  @spec close(Device.t()) :: :ok
  def close(%Device{} = dev), do: Device.close(dev)

  @doc """
  Queries the full KMS topology of an open device. Delegates to `Phosphor.Topology.inspect/2`.
  """
  @spec topology(Device.t(), keyword()) :: {:ok, Topology.t()} | {:error, term()}
  def topology(%Device{} = dev, opts \\ []), do: Topology.inspect(dev, opts)

  @doc """
  Returns a concise high-level summary of a DRM card, its driver, and connected displays.
  """
  @spec inspect_card(String.t()) :: {:ok, map()} | {:error, term()}
  def inspect_card(path \\ "/dev/dri/card0") do
    with {:ok, dev} <- open(path) do
      try do
        with {:ok, topo} <- topology(dev) do
          displays =
            topo
            |> Topology.connected_connectors()
            |> Enum.map(fn %Connector{} = c ->
              pref =
                case Mode.find(c.modes, :preferred) do
                  {:ok, m} -> "#{m.hdisplay}x#{m.vdisplay}@#{Mode.refresh_hz(m)}Hz"
                  _ -> nil
                end

              %{
                id: c.id,
                name: c.name,
                monitor_name: c.edid && c.edid.monitor_name,
                manufacturer: c.edid && c.edid.manufacturer,
                preferred_mode: pref,
                mode_count: length(c.modes),
                hdr10?: match?(%EDID{hdr: %{hdr10?: true}}, c.edid),
                hlg?: match?(%EDID{hdr: %{hlg?: true}}, c.edid),
                cec_physical_address:
                  c.edid && EDID.format_cec_address(c.edid.cec_physical_address)
              }
            end)

          {:ok,
           %{
             path: path,
             driver: dev.driver,
             connectors: length(topo.connectors),
             crtcs: length(topo.crtcs),
             planes: length(topo.planes),
             displays: displays
           }}
        end
      after
        close(dev)
      end
    end
  end
end
