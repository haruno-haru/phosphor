# Phosphor

Linux DRM/KMS atomic modesetting, DMA-BUF scanout, EDID, and HDR10 library for Elixir.

`Phosphor` speaks directly to the Linux kernel DRM UAPI (`<drm/drm.h>`, `<drm/drm_mode.h>`, `<drm/drm_fourcc.h>`) through a minimal C NIF with zero `libdrm` dependency and zero Nerves coupling. The same application code runs on standard Linux distributions (Debian, Ubuntu, Armbian, Raspberry Pi OS) and Nerves targets alike.

## Features

- **Pure Linux DRM UAPI NIF**: Zero external shared library dependencies; safe NIF resource destructors clean up `munmap`, `RMFB`, GEM handles, and file descriptors automatically.
- **Full KMS Topology Discovery**: Introspects connectors, encoders, CRTCs, universal planes, pixel formats, modes, and full property metadata (ranges, enums, bitmasks, blobs).
- **Pure-Elixir EDID & CTA-861 Parser**: Extracts manufacturer PNP ID, monitor name, HDMI CEC physical address, HDMI Forum 2.0 capabilities, BT.2020 colorimetry, and HDR10/HLG static metadata.
- **Zero-Copy Buffers & DMA-BUF (`PRIME`)**: Allocates CPU-mapped dumb buffers (`XR24`, `AR24`, `AR30`, `XR30`, `RG16`, ...) with fast native fill helpers, exports DMA-BUF fds (`PRIME_HANDLE_TO_FD`), and imports external DMA-BUF fds (`PRIME_FD_TO_HANDLE` + `ADDFB2`) from GPU, video codec, or 2D blitter workers.
- **Atomic Modesetting & Non-Blocking Page Flips**: Functional `Phosphor.Atomic` builder with automatic property name resolution, 16.16 fixed-point `SRC_*` scaling, temporary blob lifecycle tracking, and `enif_select`-driven asynchronous `FLIP_COMPLETE` / `VBLANK` events.
- **Standard Linux HDR10 & Pluggable Driver Profiles**: Encodes and decodes 32-byte `struct hdr_output_metadata` (CTA-861.3 Static Metadata Type 1) blobs for mainline KMS drivers, and provides the `Phosphor.DriverProfile` behaviour for SoC-specific driver extensions in separate board companion libraries.

## Installation

Add `phosphor` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:phosphor, "~> 0.1.0"}
  ]
end
```

On non-Linux hosts (such as macOS), the native Linux NIF build is skipped automatically so pure-Elixir modules (EDID, Mode, FourCC, Property, HDR metadata, Atomic request compilation) still compile and pass unit tests.

## Usage

```elixir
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
```

### Non-Blocking 60 FPS Page Flips

```elixir
:ok = Phosphor.Device.select_events(dev)

:ok =
  Phosphor.Atomic.new()
  |> Phosphor.Atomic.set_plane(plane.id, buffer: next_buf, crtc_id: crtc.id)
  |> Phosphor.Atomic.commit(dev,
    topology: topo,
    nonblock: true,
    page_flip_event: true,
    user_data: frame_number
  )

{:ok, [%{type: :flip_complete, sequence: seq, timestamp_ns: ts, user_data: ^frame_number}]} =
  Phosphor.Device.wait_events(dev, 1_000)
```

### Custom Driver Profiles

Board or SoC companion packages can implement `Phosphor.DriverProfile` to attach vendor-specific atomic properties (such as HDR dynamic range, wire pixel format, or plane EOTF) without coupling `Phosphor` to any specific SoC:

```elixir
defmodule MyBoard.HDRProfile do
  @behaviour Phosphor.DriverProfile

  @impl true
  def matches?(%{name: "my-soc-drm"}), do: true
  def matches?(_), do: false

  @impl true
  def configure_hdr(atomic, %{connector_id: conn_id, plane_id: plane_id}, _opts) do
    {:ok,
     atomic
     |> Phosphor.Atomic.set_property(conn_id, "dynamicrange", 2)
     |> Phosphor.Atomic.set_property(plane_id, "EOTF", 1)}
  end
end
```

## License

MIT. See [LICENSE](LICENSE).
