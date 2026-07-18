# Phosphor

Linux DRM/KMS atomic modesetting, DMA-BUF scanout, EDID, and HDR10 library for Elixir.

`Phosphor` speaks directly to the Linux kernel DRM UAPI (`<drm/drm.h>`, `<drm/drm_mode.h>`, `<drm/drm_fourcc.h>`) through a minimal C NIF with zero `libdrm` dependency and zero Nerves coupling. The same application code runs on standard Linux distributions (Debian, Ubuntu, Armbian, Raspberry Pi OS) and Nerves targets alike.

## Features

- **Pure Linux DRM UAPI NIF**: Zero external shared library dependencies (`libc.so.6` only); refcounted file descriptors and GEM handles, process-monitored `enif_select` teardown, and GC-managed `Phosphor.DmaBuf` descriptors prevent leaks and crashes.
- **Full KMS Topology Discovery**: Introspects connectors, encoders, CRTCs, universal planes, pixel formats, modes, and property metadata, with cached property lookups on `Phosphor.Device` for zero-ioctl 60 FPS commits.
- **Pure-Elixir EDID & CTA-861 Parser**: Extracts manufacturer PNP ID, sanitized monitor name, hex HDMI CEC physical address, HDMI Forum 2.0 capabilities, BT.2020 colorimetry, luminance nits, and HDR10/HLG static metadata.
- **Zero-Copy Buffers & DMA-BUF (`PRIME`)**: Allocates CPU-mapped dumb buffers (`XR24`, `AR24`, `AR30`, `XR30`, `RG24`, `RG16`, `C8  `, ...) with stride-aware row blits (`write_rows/3`) and native fill helpers, exports GC-managed `%Phosphor.DmaBuf{}` handles, and imports external DMA-BUF fds (`PRIME_FD_TO_HANDLE` + `ADDFB2`).
- **Pure Functional Atomic Modesetting**: `Phosphor.Atomic` accumulates deferred mode/HDR blobs with zero kernel side effects until `test/3` or `commit/3`, automatically creating and cleaning up blobs in `try ... after` so `test` -> `commit` works reliably.
- **Standard Linux HDR10 & Pluggable Driver Profiles**: Encodes and decodes 32-byte `struct hdr_output_metadata` blobs and automatically selects matching `Phosphor.DriverProfile` implementations via `matches?/1`.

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
{:ok, pipeline} = Phosphor.Topology.pick_pipeline(topo)
{:ok, mode} = Phosphor.Mode.find(pipeline.connector.modes, :preferred)
{:ok, buf} = Phosphor.Buffer.create_dumb(dev, mode.hdisplay, mode.vdisplay, fourcc: "XR24")
:ok = Phosphor.Buffer.fill_smpte(buf)

req =
  Phosphor.Atomic.new()
  |> Phosphor.Atomic.set_pipeline(pipeline, mode: mode, buffer: buf)

:ok = Phosphor.Atomic.test(req, dev, allow_modeset: true)
:ok = Phosphor.Atomic.commit(req, dev, allow_modeset: true)
```

### Non-Blocking 60 FPS Page Flips

```elixir
:ok =
  Phosphor.Atomic.new()
  |> Phosphor.Atomic.set_plane(pipeline.plane, buffer: next_buf, crtc: pipeline.crtc)
  |> Phosphor.Atomic.commit(dev,
    nonblock: true,
    page_flip_event: true,
    user_data: frame_number
  )

{:ok, [%{type: :flip_complete, sequence: seq, timestamp_ns: ts, user_data: ^frame_number}]} =
  Phosphor.Device.wait_events(dev, 1_000)
```

Inside a `GenServer`, call `Phosphor.Device.select_events(dev)` once and route messages in `handle_info/2` via `Phosphor.Device.handle_message(dev, msg)`.

### Custom Driver Profiles

Board or SoC companion packages can implement `Phosphor.DriverProfile` and register them via `config :phosphor, driver_profiles: [MyBoard.HDRProfile]` (or pass `profiles:` to `Phosphor.HDR.configure/3`):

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
