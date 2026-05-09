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
  @spec inspect(Device.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def inspect(%Device{ref: ref} = dev, opts \\ []) do
    probe = Keyword.get(opts, :probe, true)

    with {:ok, res} <- NIF.device_get_resources(ref),
         {:ok, plane_ids} <- NIF.device_get_plane_resources(ref) do
      prop_cache = %{}

      {connectors, prop_cache} = load_connectors(dev, res.connector_ids, probe, prop_cache)
      encoders = load_encoders(ref, res.encoder_ids)
      {crtcs, prop_cache} = load_crtcs(ref, res.crtc_ids, prop_cache)
      {planes, _prop_cache} = load_planes(ref, plane_ids, prop_cache)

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
  Picks the first connected connector, a compatible CRTC (preferring the currently
  attached one), and its primary plane.
  """
  @spec pick_pipeline(t(), keyword()) ::
          {:ok, %{connector: Connector.t(), crtc: CRTC.t(), plane: Plane.t()}}
          | {:error, :no_connected_connector | :no_compatible_crtc | :no_primary_plane}
  def pick_pipeline(%__MODULE__{} = topo, opts \\ []) do
    conn_filter = Keyword.get(opts, :connector)

    connector =
      topo
      |> connected_connectors()
      |> case do
        [] ->
          nil

        conns ->
          case conn_filter do
            nil -> List.first(conns)
            id when is_integer(id) -> Enum.find(conns, &(&1.id == id))
            name when is_binary(name) -> Enum.find(conns, &(&1.name == name))
          end
      end

    with %Connector{} <- connector || {:error, :no_connected_connector},
         [_ | _] = crtcs <- compatible_crtcs(topo, connector) |> non_empty(:no_compatible_crtc),
         active_id = Connector.crtc_id(connector),
         crtc = Enum.find(crtcs, &(&1.id == active_id)) || List.first(crtcs),
         %Plane{} = plane <- primary_plane_for_crtc(topo, crtc) || {:error, :no_primary_plane} do
      {:ok, %{connector: connector, crtc: crtc, plane: plane}}
    end
  end

  @doc """
  Looks up a property struct by object ID and property name from the topology snapshot.
  """
  @spec get_property(t(), pos_integer(), String.t()) ::
          {:ok, Property.t()} | {:error, :property_not_found}
  def get_property(%__MODULE__{object_properties: obj_props}, obj_id, prop_name) do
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

    case NIF.device_get_object_properties(ref, obj_id, obj_type) do
      {:ok, pairs} ->
        {props, _cache} = resolve_props(ref, pairs, %{})
        {:ok, props}

      {:error, _} = err ->
        err
    end
  end

  defp non_empty([], reason), do: {:error, reason}
  defp non_empty(list, _reason), do: list

  defp load_connectors(%Device{ref: ref} = dev, ids, probe, cache) do
    {rev, cache} =
      Enum.reduce(ids, {[], cache}, fn cid, {acc, c} ->
        case NIF.device_get_connector(ref, cid, probe) do
          {:ok, raw} ->
            {props, c} = resolve_props(ref, raw.props, c)
            {edid_raw, edid} = load_edid(dev, props)
            type_name = Connector.type_name(raw.connector_type)

            modes =
              raw.modes
              |> Enum.flat_map(fn bin ->
                case Mode.from_blob(bin) do
                  {:ok, m} -> [m]
                  _ -> []
                end
              end)

            conn = %Connector{
              id: raw.id,
              name: "#{type_name}-#{raw.connector_type_id}",
              type: raw.connector_type,
              type_name: type_name,
              type_id: raw.connector_type_id,
              status: Connector.decode_status(raw.connection),
              encoder_id: raw.encoder_id,
              encoder_ids: raw.encoder_ids,
              mm_width: raw.mm_width,
              mm_height: raw.mm_height,
              modes: modes,
              properties: props,
              edid_raw: edid_raw,
              edid: edid
            }

            {[conn | acc], c}

          {:error, _} ->
            {acc, c}
        end
      end)

    {Enum.reverse(rev), cache}
  end

  defp load_edid(dev, props) do
    case Map.get(props, "EDID") do
      %Property{value: blob_id} when is_integer(blob_id) and blob_id > 0 ->
        case Device.get_blob(dev, blob_id) do
          {:ok, raw} when byte_size(raw) >= 128 ->
            parsed =
              case EDID.parse(raw) do
                {:ok, e} -> e
                _ -> nil
              end

            {raw, parsed}

          _ ->
            {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  end

  defp load_encoders(ref, ids) do
    Enum.flat_map(ids, fn eid ->
      case NIF.device_get_encoder(ref, eid) do
        {:ok, raw} ->
          [
            %Encoder{
              id: raw.id,
              type: raw.encoder_type,
              crtc_id: raw.crtc_id,
              possible_crtcs: raw.possible_crtcs,
              possible_clones: raw.possible_clones
            }
          ]

        {:error, _} ->
          []
      end
    end)
  end

  defp load_crtcs(ref, ids, cache) do
    {rev, cache} =
      ids
      |> Enum.with_index()
      |> Enum.reduce({[], cache}, fn {cid, idx}, {acc, c} ->
        with {:ok, raw} <- NIF.device_get_crtc(ref, cid),
             {:ok, pairs} <- NIF.device_get_object_properties(ref, cid, @drm_mode_object_crtc) do
          {props, c} = resolve_props(ref, pairs, c)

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
            fb_id: raw.fb_id,
            x: raw.x,
            y: raw.y,
            gamma_size: raw.gamma_size,
            mode_valid: raw.mode_valid,
            mode: mode,
            properties: props
          }

          {[crtc | acc], c}
        else
          _ -> {acc, c}
        end
      end)

    {Enum.reverse(rev), cache}
  end

  defp load_planes(ref, ids, cache) do
    {rev, cache} =
      Enum.reduce(ids, {[], cache}, fn pid, {acc, c} ->
        with {:ok, raw} <- NIF.device_get_plane(ref, pid),
             {:ok, pairs} <- NIF.device_get_object_properties(ref, pid, @drm_mode_object_plane) do
          {props, c} = resolve_props(ref, pairs, c)

          plane = %Plane{
            id: raw.id,
            type: Plane.decode_type(props),
            crtc_id: raw.crtc_id,
            fb_id: raw.fb_id,
            possible_crtcs: raw.possible_crtcs,
            gamma_size: raw.gamma_size,
            formats: Enum.map(raw.formats, &FourCC.decode/1),
            properties: props
          }

          {[plane | acc], c}
        else
          _ -> {acc, c}
        end
      end)

    {Enum.reverse(rev), cache}
  end

  defp resolve_props(ref, pairs, cache) do
    Enum.reduce(pairs, {%{}, cache}, fn {prop_id, prop_val}, {map, c} ->
      case Map.fetch(c, prop_id) do
        {:ok, meta} ->
          prop = Property.from_raw(meta, prop_val)
          {Map.put(map, prop.name, prop), c}

        :error ->
          case NIF.device_get_property(ref, prop_id) do
            {:ok, meta} ->
              prop = Property.from_raw(meta, prop_val)
              {Map.put(map, prop.name, prop), Map.put(c, prop_id, meta)}

            {:error, _} ->
              {map, c}
          end
      end
    end)
  end
end
