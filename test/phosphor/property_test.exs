defmodule Phosphor.PropertyTest do
  use ExUnit.Case, async: true

  alias Phosphor.Property

  test "decodes enum property, exposes current enum_name/1, and resolves values" do
    prop =
      Property.from_raw(
        %{
          id: 2,
          flags: 0x08,
          name: "DPMS",
          values: [0, 1, 2, 3],
          enums: [{"On", 0}, {"Standby", 1}, {"Suspend", 2}, {"Off", 3}]
        },
        0
      )

    assert prop.kind == :enum
    assert Property.enum_name(prop) == "On"
    assert inspect(prop) =~ "0 (\"On\")"
    assert Property.resolve_value(prop, "Off") == {:ok, 3}
    assert Property.resolve_value(prop, 1) == {:ok, 1}

    assert {:error, {:invalid_property_value, "DPMS", "Bogus"}} =
             Property.resolve_value(prop, "Bogus")
  end

  test "decodes signed range and bitmask properties and rejects out-of-range shifts/values" do
    signed =
      Property.from_raw(
        %{
          id: 13,
          flags: 0x80,
          name: "CRTC_X",
          values: [0xFFFFFFFF80000000, 0x7FFFFFFF],
          enums: []
        },
        0xFFFFFFFFFFFFFFFC
      )

    assert signed.kind == :signed_range
    assert signed.value == -4
    assert Property.resolve_value(signed, -10) == {:ok, 0xFFFFFFFFFFFFFFF6}

    assert {:error, {:invalid_property_value, "CRTC_X", _}} =
             Property.resolve_value(signed, Bitwise.bsl(1, 64))

    bitmask =
      Property.from_raw(
        %{
          id: 97,
          flags: 0x20,
          name: "rotation",
          values: [],
          enums: [{"rotate-0", 0}, {"rotate-90", 1}, {"reflect-x", 4}, {"bad-bit", 0x80000000}]
        },
        1
      )

    assert bitmask.kind == :bitmask
    assert Property.resolve_value(bitmask, ["rotate-90", "reflect-x"]) == {:ok, 0x12}

    assert {:error, {:invalid_bitmask_shift, "rotation", 0x80000000}} =
             Property.resolve_value(bitmask, ["bad-bit"])
  end

  test "detects immutable flag" do
    imm = Property.from_raw(%{id: 8, flags: 0x0C, name: "type", values: [], enums: []}, 1)
    assert Property.immutable?(imm)
  end
end
