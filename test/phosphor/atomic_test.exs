defmodule Phosphor.AtomicTest do
  use ExUnit.Case, async: true

  alias Phosphor.{
    Atomic,
    Buffer,
    Connector,
    CRTC,
    Device,
    DriverProfile,
    HDR,
    Mode,
    Plane,
    Property,
    Topology
  }

  defmodule MockProfile do
    @behaviour Phosphor.DriverProfile

    @impl true
    def matches?(%{name: "mock-drm"}), do: true
    def matches?(_), do: false

    @impl true
    def configure_hdr(atomic, %{connector_id: cid, plane_id: pid}, opts) do
      dr = Keyword.get(opts, :dynamic_range, 2)

      {:ok,
       atomic
       |> Atomic.set_property(cid, "dynamicrange", dr)
       |> Atomic.set_property(pid, "EOTF", 1)}
    end
  end

  defp sample_topology do
    conn_props = %{
      "CRTC_ID" =>
        Property.from_raw(%{id: 20, flags: 0x40, name: "CRTC_ID", values: [], enums: []}, 99),
      "HDR_OUTPUT_METADATA" =>
        Property.from_raw(
          %{id: 149, flags: 0x10, name: "HDR_OUTPUT_METADATA", values: [], enums: []},
          0
        ),
      "Colorspace" =>
        Property.from_raw(
          %{
            id: 148,
            flags: 0x08,
            name: "Colorspace",
            values: [0, 9],
            enums: [{"Default", 0}, {"BT2020_RGB", 9}]
          },
          0
        ),
      "dynamicrange" =>
        Property.from_raw(
          %{id: 150, flags: 0x02, name: "dynamicrange", values: [0, 31], enums: []},
          1
        )
    }

    crtc_props = %{
      "ACTIVE" =>
        Property.from_raw(%{id: 22, flags: 0x02, name: "ACTIVE", values: [0, 1], enums: []}, 1),
      "MODE_ID" =>
        Property.from_raw(%{id: 23, flags: 0x10, name: "MODE_ID", values: [], enums: []}, 0)
    }

    plane_props = %{
      "FB_ID" =>
        Property.from_raw(%{id: 17, flags: 0x40, name: "FB_ID", values: [], enums: []}, 0),
      "CRTC_ID" =>
        Property.from_raw(%{id: 20, flags: 0x40, name: "CRTC_ID", values: [], enums: []}, 0),
      "SRC_X" =>
        Property.from_raw(
          %{id: 9, flags: 0x02, name: "SRC_X", values: [0, 0xFFFFFFFF], enums: []},
          0
        ),
      "SRC_Y" =>
        Property.from_raw(
          %{id: 10, flags: 0x02, name: "SRC_Y", values: [0, 0xFFFFFFFF], enums: []},
          0
        ),
      "SRC_W" =>
        Property.from_raw(
          %{id: 11, flags: 0x02, name: "SRC_W", values: [0, 0xFFFFFFFF], enums: []},
          0
        ),
      "SRC_H" =>
        Property.from_raw(
          %{id: 12, flags: 0x02, name: "SRC_H", values: [0, 0xFFFFFFFF], enums: []},
          0
        ),
      "CRTC_X" =>
        Property.from_raw(%{id: 13, flags: 0x80, name: "CRTC_X", values: [], enums: []}, 0),
      "CRTC_Y" =>
        Property.from_raw(%{id: 14, flags: 0x80, name: "CRTC_Y", values: [], enums: []}, 0),
      "CRTC_W" =>
        Property.from_raw(%{id: 15, flags: 0x02, name: "CRTC_W", values: [], enums: []}, 0),
      "CRTC_H" =>
        Property.from_raw(%{id: 16, flags: 0x02, name: "CRTC_H", values: [], enums: []}, 0),
      "EOTF" =>
        Property.from_raw(%{id: 35, flags: 0x02, name: "EOTF", values: [0, 20], enums: []}, 1)
    }

    %Topology{
      object_properties: %{
        146 => conn_props,
        99 => crtc_props,
        92 => plane_props
      }
    }
  end

  test "compiles grouped object properties with structs, 16.16 SRC coordinates, and last-write-wins" do
    topo = sample_topology()

    conn = %Connector{
      id: 146,
      name: "HDMI-A-1",
      type: 11,
      type_name: "HDMI-A",
      type_id: 1,
      status: :connected
    }

    crtc = %CRTC{id: 99, index: 0}
    plane = %Plane{id: 92, type: :primary, formats: ["XR24"]}

    buf = %Buffer{
      ref: make_ref(),
      fb_id: 169,
      handle: 1,
      width: 3840,
      height: 2160,
      pitch: 3840 * 4,
      size: 3840 * 2160 * 4,
      fourcc: "XR24",
      kind: :dumb
    }

    dev = %Device{
      ref: make_ref(),
      path: "/dev/dri/card0",
      driver: %{name: "mock-drm"},
      properties: topo.object_properties
    }

    {:ok, req} =
      Atomic.new()
      |> Atomic.set_connector(conn, crtc: crtc)
      |> Atomic.set_crtc(crtc, active: false)
      |> Atomic.set_crtc(crtc, active: true, mode_id: 500)
      |> Atomic.set_plane(plane, buffer: buf, crtc: crtc)
      |> HDR.configure(%{device: dev, connector: conn, plane: plane},
        profiles: [MockProfile],
        dynamic_range: 2
      )

    assert {:ok, grouped} = Atomic.compile(req, dev)

    assert [
             {92, plane_ops},
             {99, [{22, 1}, {23, 500}]},
             {146, [{20, 99}, {150, 2}]}
           ] = grouped

    assert Enum.into(plane_ops, %{}) == %{
             9 => 0,
             10 => 0,
             11 => Bitwise.bsl(3840, 16),
             12 => Bitwise.bsl(2160, 16),
             13 => 0,
             14 => 0,
             15 => 3840,
             16 => 2160,
             17 => 169,
             20 => 99,
             35 => 1
           }
  end

  test "pure set_mode and Standard HDR.configure queue deferred blobs cleanly" do
    topo = sample_topology()

    conn = %Connector{
      id: 146,
      name: "HDMI-A-1",
      type: 11,
      type_name: "HDMI-A",
      type_id: 1,
      status: :connected
    }

    crtc = %CRTC{id: 99, index: 0}
    plane = %Plane{id: 92, type: :primary}

    mode = %Mode{
      clock: 533_280,
      hdisplay: 3840,
      hsync_start: 3888,
      hsync_end: 3920,
      htotal: 4000,
      hskew: 0,
      vdisplay: 2160,
      vsync_start: 2163,
      vsync_end: 2168,
      vtotal: 2222,
      vscan: 0,
      vrefresh: 60,
      flags: 0x05,
      type: 0x48,
      name: "3840x2160"
    }

    {:ok, req} =
      Atomic.new()
      |> Atomic.set_pipeline(%{connector: conn, crtc: crtc, plane: plane}, mode: mode)
      |> HDR.configure(%{connector: conn, topology: topo}, mode: :hdr10)

    assert inspect(req) =~ "deferred_blobs=2"
    assert {:error, {:unmaterialized_blob, 99, "MODE_ID"}} = Atomic.compile(req, topo)
  end

  test "DriverProfile.select/2 matches registered profiles and falls back to Standard" do
    assert DriverProfile.select(%{name: "mock-drm"}, [MockProfile]) == MockProfile
    assert DriverProfile.select(%{name: "other-drm"}, [MockProfile]) == DriverProfile.Standard
  end

  test "compiles raw numeric property IDs without a topology and rejects out-of-range integers" do
    req =
      Atomic.new()
      |> Atomic.set_property(99, 22, true)
      |> Atomic.set_property(99, 23, 777)

    assert {:ok, [{99, [{22, 1}, {23, 777}]}]} = Atomic.compile(req)

    bad = Atomic.new() |> Atomic.set_property(99, 22, Bitwise.bsl(1, 64))
    assert {:error, {:invalid_raw_property_value, _}} = Atomic.compile(bad)
  end

  test "returns clear error when property name is missing or topology omitted" do
    req = Atomic.new() |> Atomic.set_property(99, "ACTIVE", true)
    assert {:error, {:topology_required_for_property_name, 99, "ACTIVE"}} = Atomic.compile(req)

    topo = sample_topology()
    req2 = Atomic.new() |> Atomic.set_property(99, "NO_SUCH_PROP", 1)
    assert {:error, {:property_not_found, 99, "NO_SUCH_PROP"}} = Atomic.compile(req2, topo)
  end

  test "encodes atomic commit flags cleanly" do
    assert Atomic.encode_flags(allow_modeset: true) == 0x0400
    assert Atomic.encode_flags(nonblock: true, page_flip_event: true) == 0x0201
    assert Atomic.encode_flags(test_only: true) == 0x0100
  end
end
