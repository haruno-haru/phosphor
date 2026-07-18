defmodule Phosphor.Property do
  @moduledoc """
  DRM KMS object property metadata and enum/bitmask value resolution.
  """

  import Bitwise

  @prop_pending 1 <<< 0
  @prop_range 1 <<< 1
  @prop_immutable 1 <<< 2
  @prop_enum 1 <<< 3
  @prop_blob 1 <<< 4
  @prop_bitmask 1 <<< 5
  @prop_extended_type 0x0000FFC0
  @prop_object 1 <<< 6
  @prop_signed_range 2 <<< 6
  @prop_atomic 0x80000000

  @u64_max 0xFFFFFFFFFFFFFFFF
  @i64_min -0x8000000000000000
  @i64_max 0x7FFFFFFFFFFFFFFF

  @type kind :: :range | :signed_range | :enum | :bitmask | :blob | :object | :unknown

  defstruct [
    :id,
    :name,
    :kind,
    :value,
    flags: [],
    raw_flags: 0,
    values: [],
    enums: []
  ]

  @type t :: %__MODULE__{
          id: pos_integer(),
          name: String.t(),
          kind: kind(),
          value: integer() | nil,
          flags: [atom()],
          raw_flags: non_neg_integer(),
          values: [integer()],
          enums: [{String.t(), non_neg_integer()}]
        }

  @doc """
  Builds a `%Phosphor.Property{}` struct from a raw NIF property map and current value.
  """
  @spec from_raw(map(), integer() | nil) :: t()
  def from_raw(%{id: id, flags: raw_flags, name: name, values: values, enums: enums}, value) do
    kind = decode_kind(raw_flags)

    decoded_values =
      if kind == :signed_range do
        Enum.map(values, &to_signed_64/1)
      else
        values
      end

    %__MODULE__{
      id: id,
      name: name,
      kind: kind,
      value:
        if(kind == :signed_range and is_integer(value), do: to_signed_64(value), else: value),
      flags: decode_flags(raw_flags),
      raw_flags: raw_flags,
      values: decoded_values,
      enums: enums
    }
  end

  @doc """
  Returns `true` if the property is marked `DRM_MODE_PROP_IMMUTABLE`.
  """
  @spec immutable?(t()) :: boolean()
  def immutable?(%__MODULE__{flags: flags}), do: :immutable in flags

  @doc """
  Returns the current enum name for an `:enum` property, or `nil` if unavailable.
  """
  @spec enum_name(t()) :: String.t() | nil
  def enum_name(%__MODULE__{kind: :enum, value: val, enums: enums}) when is_integer(val) do
    case List.keyfind(enums, val, 1) do
      {name, ^val} -> name
      nil -> nil
    end
  end

  def enum_name(%__MODULE__{}), do: nil

  @doc """
  Resolves an integer, boolean, enum name string, or list of bitmask names into a raw u64 value.
  """
  @spec resolve_value(t(), integer() | boolean() | String.t() | [String.t()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def resolve_value(%__MODULE__{}, val)
      when is_integer(val) and val >= 0 and val <= @u64_max do
    {:ok, val}
  end

  def resolve_value(%__MODULE__{kind: :signed_range}, val)
      when is_integer(val) and val >= @i64_min and val <= @i64_max do
    {:ok, val &&& @u64_max}
  end

  def resolve_value(%__MODULE__{}, true), do: {:ok, 1}
  def resolve_value(%__MODULE__{}, false), do: {:ok, 0}

  def resolve_value(%__MODULE__{kind: :enum, enums: enums, name: prop_name}, enum_name)
      when is_binary(enum_name) do
    case List.keyfind(enums, enum_name, 0) do
      {^enum_name, val} when is_integer(val) and val >= 0 and val <= @u64_max ->
        {:ok, val}

      _ ->
        {:error, {:invalid_property_value, prop_name, enum_name}}
    end
  end

  def resolve_value(%__MODULE__{kind: :bitmask, enums: enums, name: prop_name}, names)
      when is_list(names) do
    Enum.reduce_while(names, {:ok, 0}, fn name, {:ok, acc} ->
      case List.keyfind(enums, name, 0) do
        {^name, bit} when is_integer(bit) and bit >= 0 and bit <= 63 ->
          {:cont, {:ok, acc ||| 1 <<< bit}}

        {^name, bit} ->
          {:halt, {:error, {:invalid_bitmask_shift, prop_name, bit}}}

        nil ->
          {:halt, {:error, {:invalid_property_value, prop_name, name}}}
      end
    end)
  end

  def resolve_value(%__MODULE__{name: prop_name}, other) do
    {:error, {:invalid_property_value, prop_name, other}}
  end

  defp decode_kind(flags) do
    ext = flags &&& @prop_extended_type

    cond do
      ext == @prop_object -> :object
      ext == @prop_signed_range -> :signed_range
      (flags &&& @prop_range) != 0 -> :range
      (flags &&& @prop_enum) != 0 -> :enum
      (flags &&& @prop_bitmask) != 0 -> :bitmask
      (flags &&& @prop_blob) != 0 -> :blob
      true -> :unknown
    end
  end

  defp decode_flags(flags) do
    []
    |> maybe_add((flags &&& @prop_pending) != 0, :pending)
    |> maybe_add((flags &&& @prop_immutable) != 0, :immutable)
    |> maybe_add((flags &&& @prop_atomic) != 0, :atomic)
    |> Enum.reverse()
  end

  defp maybe_add(list, true, item), do: [item | list]
  defp maybe_add(list, false, _item), do: list

  defp to_signed_64(u) when u >= 0x8000000000000000, do: u - 0x10000000000000000
  defp to_signed_64(u), do: u

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Property{id: id, name: name, kind: kind, value: val} = prop, _opts) do
      rendered_val =
        case Phosphor.Property.enum_name(prop) do
          nil -> Kernel.inspect(val)
          ename -> "#{val} (#{Kernel.inspect(ename)})"
        end

      concat([
        "#Phosphor.Property<",
        to_string(id),
        " ",
        Kernel.inspect(name),
        " ",
        to_string(kind),
        "=",
        rendered_val,
        ">"
      ])
    end
  end
end
