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
      {:ok, pipeline} = Phosphor.Topology.pick_pipeline(topo)
      {:ok, mode} = Phosphor.Mode.find(pipeline.connector.modes, :preferred)
      {:ok, buf} = Phosphor.Buffer.create_dumb(dev, mode.hdisplay, mode.vdisplay, fourcc: "XR24")
      :ok = Phosphor.Buffer.fill_smpte(buf)

      req =
        Phosphor.Atomic.new()
        |> Phosphor.Atomic.set_pipeline(pipeline, mode: mode, buffer: buf)

      :ok = Phosphor.Atomic.test(req, dev, allow_modeset: true)
      :ok = Phosphor.Atomic.commit(req, dev, allow_modeset: true)
  """

  alias Phosphor.{Connector, Device, EDID, Mode, NIF, Topology}

  @doc """
  Returns `true` when the Linux DRM/KMS NIF is loaded and available.
  """
  @spec available?() :: boolean()
  def available?, do: NIF.loaded?()

  @doc """
  Returns the underlying NIF load failure reason when `available?/0` is `false`, or `nil`.
  """
  @spec load_error() :: term() | nil
  def load_error, do: NIF.load_error()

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
  Opens a DRM card node, runs `fun.(dev)`, and guarantees `close/1` is called afterward.
  """
  @spec with_device(String.t(), keyword(), (Device.t() -> result)) :: result | {:error, term()}
        when result: var
  def with_device(path \\ "/dev/dri/card0", opts \\ [], fun),
    do: Device.with_device(path, opts, fun)

  @doc """
  Closes a DRM card node. Delegates to `Phosphor.Device.close/1`.
  """
  @spec close(Device.t()) :: :ok
  def close(%Device{} = dev), do: Device.close(dev)

  @doc """
  Queries the full KMS topology of an open device. Delegates to `Phosphor.Topology.discover/2`.
  """
  @spec topology(Device.t(), keyword()) :: {:ok, Topology.t()} | {:error, term()}
  def topology(%Device{} = dev, opts \\ []), do: Topology.discover(dev, opts)

  @doc """
  Returns a concise high-level summary of a DRM card, its driver, and connected displays.
  """
  @spec inspect_card(String.t()) :: {:ok, map()} | {:error, term()}
  def inspect_card(path \\ "/dev/dri/card0") do
    with_device(path, [cache_properties: false], fn dev ->
      with {:ok, topo} <- topology(dev) do
        displays =
          topo
          |> Topology.connected_connectors()
          |> Enum.map(fn %Connector{} = c ->
            pref =
              case Mode.find(c.modes, :preferred) do
                {:ok, m} -> Mode.format(m)
                _ -> nil
              end

            %{
              id: c.id,
              name: c.name,
              monitor_name: c.edid && c.edid.monitor_name,
              manufacturer: c.edid && c.edid.manufacturer,
              preferred_mode: pref,
              mode_count: length(c.modes),
              hdr10: EDID.hdr10?(c.edid),
              hlg: EDID.hlg?(c.edid),
              cec_physical_address: c.edid && EDID.format_cec_address(c.edid.cec_physical_address)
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
    end)
  end
end
