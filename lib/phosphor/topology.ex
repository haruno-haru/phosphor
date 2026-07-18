defmodule Phosphor.Topology do
  @moduledoc """
  Introspects the full KMS resource graph (connectors, encoders, CRTCs, planes,
  properties, modes, and EDID) of an open `Phosphor.Device`.
  """

  import Bitwise

  alias Phosphor.{Connector, CRTC, Device, EDID, Encoder, FourCC, Mode, NIF, Plane, Property}

  @drm_mode_object_crtc 0xCCCCCCCC
  @drm_mode_object_connector 0xC0C0C0C0
  @drm_mode_object_plane 0xEEEEEEEE

  @fatal_errors [:closed, :enodev, :ebadf, :eperm, :eacces, :enomem]

  defstruct [
    :min_width,
    :max_width,
    :min_height,
    :max_height,
    connectors: [],
    encoders: [],
    crtcs: [],
    planes: [],
    object_properties: %{}
  ]

  @type t :: %__MODULE__{
          min_width: non_neg_integer(),
          max_width: non_neg_integer(),
          min_height: non_neg_integer(),
          max_height: non_neg_integer(),
          connectors: [Connector.t()],
          encoders: [Encoder.t()],
          crtcs: [CRTC.t()],
          planes: [Plane.t()],
          object_properties: %{optional(pos_integer()) => %{optional(String.t()) => Property.t()}}
        }

  @doc """
  Queries the complete KMS topology of `dev`.

  ## Options
    * `:probe` - if `true` (default), asks the kernel to probe connector HPD/EDID;
      if `false`, reads current cached connector state without triggering a probe.
  """
  @spec discover(Device.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def discover(%Device{ref: ref} = dev, opts \\ []) do
    probe = Keyword.get(opts, :probe, true)

    with {:ok, res} <- NIF.device_get_resources(ref),
         {:ok, plane_ids} <- NIF.device_get_plane_resources(ref),
         {:ok, connectors, prop_cache} <- load_connectors(dev, res.connector_ids, probe, %{}),
         {:ok, encoders} <- load_encoders(ref, res.encoder_ids),
         {:ok, crtcs, prop_cache} <- load_crtcs(ref, res.crtc_ids, prop_cache),
         {:ok, planes, _prop_cache} <- load_planes(ref, plane_ids, prop_cache) do
      obj_props =
        Map.new(
          Enum.map(connectors, &{&1.id, &1.properties}) ++
            Enum.map(crtcs, &{&1.id, &1.properties}) ++
            Enum.map(planes, &{&1.id, &1.properties})
        )

      {:ok,
       %__MODULE__{
         min_width: res.min_width,
         max_width: res.max_width,
         min_height: res.min_height,
         max_height: res.max_height,
         connectors: connectors,
         encoders: encoders,
         crtcs: crtcs,
         planes: planes,
         object_properties: obj_props
       }}
    end
  end

  @doc """
  Alias for `discover/2`.
  """
  @spec inspect(Device.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def inspect(%Device{} = dev, opts \\ []), do: discover(dev, opts)

  @doc """
  Fetches a lightweight `%{object_id => %{prop_name => %Phosphor.Property{}}}` map
  for all connectors, CRTCs, and planes without triggering connector probing or EDID reads.
  """
  @spec fetch_property_cache(Device.t()) :: {:ok, Device.property_cache()} | {:error, term()}
  def fetch_property_cache(%Device{ref: ref}) do
    with {:ok, res} <- NIF.device_get_resources(ref),
         {:ok, plane_ids} <- NIF.device_get_plane_resources(ref) do
      targets =
        Enum.map(res.connector_ids, &{&1, @drm_mode_object_connector}) ++
          Enum.map(res.crtc_ids, &{&1, @drm_mode_object_crtc}) ++
          Enum.map(plane_ids, &{&1, @drm_mode_object_plane})

      Enum.reduce_while(targets, {:ok, %{}, %{}}, fn {obj_id, obj_type}, {:ok, out, cache} ->
        case NIF.device_get_object_properties(ref, obj_id, obj_type) do
          {:ok, pairs} ->
            case resolve_props(ref, pairs, cache) do
              {:ok, props, next_cache} -> {:cont, {:ok, Map.put(out, obj_id, props), next_cache}}
              {:error, _} = err -> {:halt, err}
            end

          {:error, reason} when reason in @fatal_errors ->
            {:halt, {:error, reason}}

          {:error, _} ->
            {:cont, {:ok, out, cache}}
        end
      end)
      |> case do
        {:ok, out, _cache} -> {:ok, out}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Refreshes a single connector (useful after HDMI/DP hotplug without scanning the entire card).
  """
  @spec refresh_connector(Device.t(), Connector.t() | pos_integer(), keyword()) ::
          {:ok, Connector.t()} | {:error, term()}
  def refresh_connector(dev, conn_or_id, opts \\ [])

  def refresh_connector(%Device{} = dev, %Connector{id: id}, opts),
    do: refresh_connector(dev, id, opts)

  def refresh_connector(%Device{ref: ref} = dev, conn_id, opts)
      when is_integer(conn_id) and conn_id > 0 do
    probe = Keyword.get(opts, :probe, true)

    with {:ok, raw} <- NIF.device_get_connector(ref, conn_id, probe),
         {:ok, props, _cache} <- resolve_props(ref, raw.props, %{}) do
      {:ok, build_connector(dev, raw, props)}
    end
  end

  @doc """
  Returns all connectors whose status is `:connected`.
  """
  @spec connected_connectors(t()) :: [Connector.t()]
  def connected_connectors(%__MODULE__{connectors: conns}) do
    Enum.filter(conns, &(&1.status == :connected))
  end

  @doc """
  Returns all CRTCs compatible with `connector` via its encoders' `possible_crtcs` bitmasks.
  """
  @spec compatible_crtcs(t(), Connector.t()) :: [CRTC.t()]
  def compatible_crtcs(%__MODULE__{encoders: encoders, crtcs: crtcs}, %Connector{
        encoder_ids: enc_ids
      }) do
    enc_map = Map.new(encoders, &{&1.id, &1})

    mask =
      Enum.reduce(enc_ids, 0, fn eid, acc ->
        case Map.get(enc_map, eid) do
          %Encoder{possible_crtcs: m} -> acc ||| m
          nil -> acc
        end
      end)

    Enum.filter(crtcs, fn %CRTC{index: idx} -> (mask &&& 1 <<< idx) != 0 end)
  end

  @doc """
  Returns the primary plane compatible with `crtc` (or `nil` if none matches).
  """
  @spec primary_plane_for_crtc(t(), CRTC.t()) :: Plane.t() | nil
  def primary_plane_for_crtc(%__MODULE__{planes: planes}, %CRTC{index: idx}) do
    Enum.find(planes, fn %Plane{type: type, possible_crtcs: mask} ->
      type == :primary and (mask &&& 1 <<< idx) != 0
    end)
  end

  @doc """
  Returns all planes compatible with `crtc`.
  """
  @spec planes_for_crtc(t(), CRTC.t()) :: [Plane.t()]
  def planes_for_crtc(%__MODULE__{planes: planes}, %CRTC{index: idx}) do
    Enum.filter(planes, fn %Plane{possible_crtcs: mask} ->
      (mask &&& 1 <<< idx) != 0
    end)
  end

  @doc """
  Picks a connected connector, a compatible CRTC (preferring the currently attached one),
  and a compatible plane.

  ## Options
    * `:connector` - filter by connector ID, name (`"HDMI-A-1"`), `%Connector{}`,
      `:hdr10`, `:hlg`, or a predicate function `(Connector.t() -> boolean())`
    * `:plane_type` - `:primary` (default) or `:overlay`
    * `:format` - optional FourCC string or code (e.g. `"AR30"`) that the selected plane must support
  """
  @spec pick_pipeline(t(), keyword()) ::
          {:ok, %{connector: Connector.t(), crtc: CRTC.t(), plane: Plane.t()}}
          | {:error, term()}
  def pick_pipeline(%__MODULE__{} = topo, opts \\ []) do
    conn_filter = Keyword.get(opts, :connector)
    plane_type = Keyword.get(opts, :plane_type, :primary)
    format_filter = Keyword.get(opts, :format)

    with {:ok, connector} <- select_connector(connected_connectors(topo), conn_filter),
         [_ | _] = crtcs <- compatible_crtcs(topo, connector) |> non_empty(:no_compatible_crtc),
         active_id = Connector.crtc_id(connector),
         crtc = Enum.find(crtcs, &(&1.id == active_id)) || List.first(crtcs),
         {:ok, plane} <- select_plane(topo, crtc, plane_type, format_filter) do
      {:ok, %{connector: connector, crtc: crtc, plane: plane}}
    end
  end

  @doc """
  Looks up a property struct by object ID and property name from a `%Phosphor.Topology{}`,
  `%Phosphor.Device{}`, or property cache map.
  """
  @spec get_property(t() | Device.t() | Device.property_cache(), pos_integer(), String.t()) ::
          {:ok, Property.t()} | {:error, :property_not_found}
  def get_property(%__MODULE__{object_properties: obj_props}, obj_id, prop_name) do
    get_property(obj_props, obj_id, prop_name)
  end

  def get_property(%Device{properties: obj_props}, obj_id, prop_name) do
    get_property(obj_props, obj_id, prop_name)
  end

  def get_property(obj_props, obj_id, prop_name) when is_map(obj_props) do
    case obj_props |> Map.get(obj_id, %{}) |> Map.get(prop_name) do
      %Property{} = prop -> {:ok, prop}
      nil -> {:error, :property_not_found}
    end
  end

  @doc false
  @spec fetch_object_properties(Device.t(), pos_integer(), :connector | :crtc | :plane) ::
          {:ok, %{optional(String.t()) => Property.t()}} | {:error, term()}
  def fetch_object_properties(%Device{ref: ref}, obj_id, kind) do
    obj_type =
      case kind do
        :connector -> @drm_mode_object_connector
        :crtc -> @drm_mode_object_crtc
        :plane -> @drm_mode_object_plane
      end

    with {:ok, pairs} <- NIF.device_get_object_properties(ref, obj_id, obj_type),
         {:ok, props, _cache} <- resolve_props(ref, pairs, %{}) do
      {:ok, props}
    end
  end

  defp select_connector([], _filter), do: {:error, :no_connected_connector}

  defp select_connector(conns, nil), do: {:ok, List.first(conns)}

  defp select_connector(conns, %Connector{id: id}), do: select_connector(conns, id)

  defp select_connector(conns, id) when is_integer(id) do
    case Enum.find(conns, &(&1.id == id)) do
      %Connector{} = c -> {:ok, c}
      nil -> {:error, :no_connected_connector}
    end
  end

  defp select_connector(conns, name) when is_binary(name) do
    case Enum.find(conns, &(&1.name == name)) do
      %Connector{} = c -> {:ok, c}
      nil -> {:error, :no_connected_connector}
    end
  end

  defp select_connector(conns, :hdr10) do
    case Enum.find(conns, &EDID.hdr10?(&1.edid)) do
      %Connector{} = c -> {:ok, c}
      nil -> {:error, :no_connected_connector}
    end
  end

  defp select_connector(conns, :hlg) do
    case Enum.find(conns, &EDID.hlg?(&1.edid)) do
      %Connector{} = c -> {:ok, c}
      nil -> {:error, :no_connected_connector}
    end
  end

  defp select_connector(conns, pred) when is_function(pred, 1) do
    case Enum.find(conns, pred) do
      %Connector{} = c -> {:ok, c}
      nil -> {:error, :no_connected_connector}
    end
  end

  defp select_connector(_conns, other), do: {:error, {:invalid_connector_filter, other}}

  defp select_plane(topo, crtc, plane_type, format_filter) do
    candidates =
      topo
      |> planes_for_crtc(crtc)
      |> Enum.filter(&(&1.type == plane_type))
      |> then(fn list ->
        if format_filter do
          Enum.filter(list, &Plane.supports_format?(&1, format_filter))
        else
          list
        end
      end)

    case candidates do
      [plane | _] ->
        {:ok, plane}

      [] ->
        {:error, if(plane_type == :primary, do: :no_primary_plane, else: :no_compatible_plane)}
    end
  end

  defp non_empty([], reason), do: {:error, reason}
  defp non_empty(list, _reason), do: list

  defp load_connectors(%Device{ref: ref} = dev, ids, probe, cache) do
    Enum.reduce_while(ids, {:ok, [], cache}, fn cid, {:ok, acc, c} ->
      case NIF.device_get_connector(ref, cid, probe) do
        {:ok, raw} ->
          case resolve_props(ref, raw.props, c) do
            {:ok, props, next_c} ->
              conn = build_connector(dev, raw, props)
              {:cont, {:ok, [conn | acc], next_c}}

            {:error, _} = err ->
              {:halt, err}
          end

        {:error, reason} when reason in @fatal_errors ->
          {:halt, {:error, reason}}

        {:error, _} ->
          {:cont, {:ok, acc, c}}
      end
    end)
    |> case do
      {:ok, rev, final_cache} -> {:ok, Enum.reverse(rev), final_cache}
      {:error, _} = err -> err
    end
  end

  defp build_connector(dev, raw, props) do
    {edid_raw, edid, edid_error} = load_edid(dev, props)
    type_name = Connector.type_name(raw.connector_type)

    modes =
      raw.modes
      |> Enum.flat_map(fn bin ->
        case Mode.from_blob(bin) do
          {:ok, m} -> [m]
          _ -> []
        end
      end)

    %Connector{
      id: raw.id,
      name: "#{type_name}-#{raw.connector_type_id}",
      type: raw.connector_type,
      type_name: type_name,
      type_id: raw.connector_type_id,
      status: Connector.decode_status(raw.connection),
      encoder_id: zero_to_nil(raw.encoder_id),
      encoder_ids: raw.encoder_ids,
      mm_width: raw.mm_width,
      mm_height: raw.mm_height,
      modes: modes,
      properties: props,
      edid_raw: edid_raw,
      edid: edid,
      edid_error: edid_error
    }
  end

  defp load_edid(dev, props) do
    case Map.get(props, "EDID") do
      %Property{value: blob_id} when is_integer(blob_id) and blob_id > 0 ->
        case Device.get_blob(dev, blob_id) do
          {:ok, raw} when byte_size(raw) >= 128 ->
            case EDID.parse(raw) do
              {:ok, parsed} -> {raw, parsed, nil}
              {:error, reason} -> {raw, nil, reason}
            end

          {:ok, <<>>} ->
            {nil, nil, nil}

          {:ok, raw} ->
            {raw, nil, :invalid_edid_length}

          {:error, reason} ->
            {nil, nil, reason}
        end

      _ ->
        {nil, nil, nil}
    end
  end

  defp load_encoders(ref, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn eid, {:ok, acc} ->
      case NIF.device_get_encoder(ref, eid) do
        {:ok, raw} ->
          enc = %Encoder{
            id: raw.id,
            type: raw.encoder_type,
            crtc_id: zero_to_nil(raw.crtc_id),
            possible_crtcs: raw.possible_crtcs,
            possible_clones: raw.possible_clones
          }

          {:cont, {:ok, [enc | acc]}}

        {:error, reason} when reason in @fatal_errors ->
          {:halt, {:error, reason}}

        {:error, _} ->
          {:cont, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp load_crtcs(ref, ids, cache) do
    ids
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], cache}, fn {cid, idx}, {:ok, acc, c} ->
      with {:ok, raw} <- NIF.device_get_crtc(ref, cid),
           {:ok, pairs} <- NIF.device_get_object_properties(ref, cid, @drm_mode_object_crtc),
           {:ok, props, next_c} <- resolve_props(ref, pairs, c) do
        mode =
          if raw.mode_valid do
            case Mode.from_blob(raw.mode) do
              {:ok, m} -> m
              _ -> nil
            end
          end

        crtc = %CRTC{
          id: raw.id,
          index: idx,
          fb_id: zero_to_nil(raw.fb_id),
          x: raw.x,
          y: raw.y,
          gamma_size: raw.gamma_size,
          mode_valid: raw.mode_valid,
          mode: mode,
          properties: props
        }

        {:cont, {:ok, [crtc | acc], next_c}}
      else
        {:error, reason} when reason in @fatal_errors -> {:halt, {:error, reason}}
        {:error, _} -> {:cont, {:ok, acc, c}}
      end
    end)
    |> case do
      {:ok, rev, final_cache} -> {:ok, Enum.reverse(rev), final_cache}
      {:error, _} = err -> err
    end
  end

  defp load_planes(ref, ids, cache) do
    Enum.reduce_while(ids, {:ok, [], cache}, fn pid, {:ok, acc, c} ->
      with {:ok, raw} <- NIF.device_get_plane(ref, pid),
           {:ok, pairs} <- NIF.device_get_object_properties(ref, pid, @drm_mode_object_plane),
           {:ok, props, next_c} <- resolve_props(ref, pairs, c) do
        plane = %Plane{
          id: raw.id,
          type: Plane.decode_type(props),
          crtc_id: zero_to_nil(raw.crtc_id),
          fb_id: zero_to_nil(raw.fb_id),
          possible_crtcs: raw.possible_crtcs,
          gamma_size: raw.gamma_size,
          formats: Enum.map(raw.formats, &FourCC.decode/1),
          properties: props
        }

        {:cont, {:ok, [plane | acc], next_c}}
      else
        {:error, reason} when reason in @fatal_errors -> {:halt, {:error, reason}}
        {:error, _} -> {:cont, {:ok, acc, c}}
      end
    end)
    |> case do
      {:ok, rev, final_cache} -> {:ok, Enum.reverse(rev), final_cache}
      {:error, _} = err -> err
    end
  end

  defp resolve_props(ref, pairs, cache) do
    Enum.reduce_while(pairs, {:ok, %{}, cache}, fn {prop_id, prop_val}, {:ok, map, c} ->
      case Map.fetch(c, prop_id) do
        {:ok, meta} ->
          prop = Property.from_raw(meta, prop_val)
          {:cont, {:ok, Map.put(map, prop.name, prop), c}}

        :error ->
          case NIF.device_get_property(ref, prop_id) do
            {:ok, meta} ->
              prop = Property.from_raw(meta, prop_val)
              {:cont, {:ok, Map.put(map, prop.name, prop), Map.put(c, prop_id, meta)}}

            {:error, reason} when reason in @fatal_errors ->
              {:halt, {:error, reason}}

            {:error, _} ->
              {:cont, {:ok, map, c}}
          end
      end
    end)
  end

  defp zero_to_nil(0), do: nil
  defp zero_to_nil(id) when is_integer(id) and id > 0, do: id
  defp zero_to_nil(_), do: nil

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Topology{} = topo, _opts) do
      connected = topo |> Phosphor.Topology.connected_connectors() |> Enum.map(& &1.name)

      concat([
        "#Phosphor.Topology<connectors=",
        to_string(length(topo.connectors)),
        " connected=",
        Kernel.inspect(connected),
        " crtcs=",
        to_string(length(topo.crtcs)),
        " planes=",
        to_string(length(topo.planes)),
        ">"
      ])
    end
  end
end
