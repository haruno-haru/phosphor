defmodule Phosphor.AtomicTest do
  use ExUnit.Case, async: true

  alias Phosphor.{Atomic, Buffer, Property, Topology}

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

  test "compiles grouped object properties with 16.16 fixed-point SRC coordinates and last-write-wins" do
    topo = sample_topology()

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

    {:ok, req} =
      Atomic.new()
      |> Atomic.set_connector(146, crtc_id: 99)
      |> Atomic.set_crtc(99, active: false)
      |> Atomic.set_crtc(99, active: true, mode_id: 500)
      |> Atomic.set_plane(92, buffer: buf, crtc_id: 99)
      |> Atomic.apply_profile(MockProfile, %{connector_id: 146, plane_id: 92}, dynamic_range: 2)

    assert {:ok, grouped} = Atomic.compile(req, topo)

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

  test "compiles raw numeric property IDs without a topology" do
    req =
      Atomic.new()
      |> Atomic.set_property(99, 22, true)
      |> Atomic.set_property(99, 23, 777)

    assert {:ok, [{99, [{22, 1}, {23, 777}]}]} = Atomic.compile(req)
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
