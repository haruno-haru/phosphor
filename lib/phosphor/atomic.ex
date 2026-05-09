defmodule Phosphor.Atomic do
  @moduledoc """
  Functional builder and executor for Linux DRM atomic commits (`DRM_IOCTL_MODE_ATOMIC`).

  Supports arbitrary object property mutations (by property name or numeric ID),
  high-level helpers for CRTC, connector, and plane updates (with automatic 16.16
  fixed-point `SRC_*` conversion), temporary blob cleanup, and pluggable
  `Phosphor.DriverProfile` extensions.
  """

  import Bitwise

  alias Phosphor.{Buffer, Device, Mode, NIF, Property, Topology}

  @flag_page_flip_event 0x01
  @flag_page_flip_async 0x02
  @flag_test_only 0x0100
  @flag_nonblock 0x0200
  @flag_allow_modeset 0x0400

  defstruct ops: [], owned_blobs: []

  @type prop_ref :: pos_integer() | String.t()
  @type prop_value :: integer() | boolean() | String.t() | [String.t()]
  @type op :: {pos_integer(), prop_ref(), prop_value()}

  @type t :: %__MODULE__{
          ops: [op()],
          owned_blobs: [pos_integer()]
        }

  @doc """
  Creates an empty atomic commit request.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Adds a property mutation `{object_id, prop_id_or_name, value}` to the request.

  Later mutations to the same `{object_id, prop}` override earlier ones when committed.
  """
  @spec set_property(t(), pos_integer(), prop_ref(), prop_value()) :: t()
  def set_property(%__MODULE__{ops: ops} = req, object_id, prop, value)
      when is_integer(object_id) and object_id > 0 do
    %{req | ops: [{object_id, prop, value} | ops]}
  end

  @doc """
  Registers a kernel blob ID to be automatically destroyed after `commit/3` finishes.
  """
  @spec track_blob(t(), pos_integer()) :: t()
  def track_blob(%__MODULE__{owned_blobs: blobs} = req, blob_id)
      when is_integer(blob_id) and blob_id > 0 do
    %{req | owned_blobs: [blob_id | blobs]}
  end

  @doc """
  Configures a connector's `CRTC_ID` property (`0` disables the connector).
  """
  @spec set_connector(t(), pos_integer(), keyword()) :: t()
  def set_connector(%__MODULE__{} = req, connector_id, opts) do
    case Keyword.fetch(opts, :crtc_id) do
      {:ok, crtc_id} -> set_property(req, connector_id, "CRTC_ID", crtc_id)
      :error -> req
    end
  end

  @doc """
  Configures a CRTC's `ACTIVE` and/or `MODE_ID` properties.

  ## Options
    * `:active` - boolean (`true` or `false`)
    * `:mode_id` - integer mode blob ID (`0` clears mode)
  """
  @spec set_crtc(t(), pos_integer(), keyword()) :: t()
  def set_crtc(%__MODULE__{} = req, crtc_id, opts) do
    req
    |> maybe_put(crtc_id, "ACTIVE", Keyword.get(opts, :active))
    |> maybe_put(crtc_id, "MODE_ID", Keyword.get(opts, :mode_id))
  end

  @doc """
  Creates a mode blob for `mode`, attaches it to `crtc_id` as `MODE_ID`, sets
  `ACTIVE` to `true`, and tracks the temporary blob for cleanup after commit.
  """
  @spec set_mode(t(), Device.t(), pos_integer(), Mode.t()) :: {:ok, t()} | {:error, term()}
  def set_mode(%__MODULE__{} = req, %Device{} = dev, crtc_id, %Mode{} = mode) do
    with {:ok, blob_id} <- Device.create_blob(dev, Mode.to_blob(mode)) do
      updated =
        req
        |> track_blob(blob_id)
        |> set_crtc(crtc_id, active: true, mode_id: blob_id)

      {:ok, updated}
    end
  end

  @doc """
  Configures a plane's framebuffer, CRTC attachment, and source/destination rectangles.

  Source coordinates (`:src_x`, `:src_y`, `:src_w`, `:src_h`) are given in whole
  pixels and automatically converted to DRM's 16.16 fixed-point format.

  Passing `:buffer` (`%Phosphor.Buffer{}`) automatically populates `:fb_id` and
  defaults `:src_w`/`:src_h` and `:crtc_w`/`:crtc_h` to the buffer dimensions.
  """
  @spec set_plane(t(), pos_integer(), keyword()) :: t()
  def set_plane(%__MODULE__{} = req, plane_id, opts) do
    opts =
      case Keyword.get(opts, :buffer) do
        %Buffer{fb_id: fb_id, width: w, height: h} ->
          opts
          |> Keyword.put_new(:fb_id, fb_id)
          |> Keyword.put_new(:src_x, 0)
          |> Keyword.put_new(:src_y, 0)
          |> Keyword.put_new(:src_w, w)
          |> Keyword.put_new(:src_h, h)
          |> Keyword.put_new(:crtc_x, 0)
          |> Keyword.put_new(:crtc_y, 0)
          |> Keyword.put_new(:crtc_w, w)
          |> Keyword.put_new(:crtc_h, h)

        nil ->
          opts
      end

    req
    |> maybe_put(plane_id, "FB_ID", Keyword.get(opts, :fb_id))
    |> maybe_put(plane_id, "CRTC_ID", Keyword.get(opts, :crtc_id))
    |> maybe_put_fp16(plane_id, "SRC_X", Keyword.get(opts, :src_x))
    |> maybe_put_fp16(plane_id, "SRC_Y", Keyword.get(opts, :src_y))
    |> maybe_put_fp16(plane_id, "SRC_W", Keyword.get(opts, :src_w))
    |> maybe_put_fp16(plane_id, "SRC_H", Keyword.get(opts, :src_h))
    |> maybe_put(plane_id, "CRTC_X", Keyword.get(opts, :crtc_x))
    |> maybe_put(plane_id, "CRTC_Y", Keyword.get(opts, :crtc_y))
    |> maybe_put(plane_id, "CRTC_W", Keyword.get(opts, :crtc_w))
    |> maybe_put(plane_id, "CRTC_H", Keyword.get(opts, :crtc_h))
  end

  @doc """
  Disables a plane by setting `FB_ID = 0` and `CRTC_ID = 0`.
  """
  @spec disable_plane(t(), pos_integer()) :: t()
  def disable_plane(%__MODULE__{} = req, plane_id) do
    set_plane(req, plane_id, fb_id: 0, crtc_id: 0)
  end

  @doc """
  Applies a `Phosphor.DriverProfile` HDR configuration callback to the request.
  """
  @spec apply_profile(t(), module(), map(), keyword()) :: {:ok, t()} | {:error, term()}
  def apply_profile(%__MODULE__{} = req, profile_module, context, opts \\ [])
      when is_atom(profile_module) and is_map(context) do
    profile_module.configure_hdr(req, context, opts)
  end

  @doc """
  Compiles the queued property mutations into grouped `{obj_id, [{prop_id, u64_val}]}`
  tuples using a `%Phosphor.Topology{}` property map (usable offline in unit tests).
  """
  @spec compile(t(), Topology.t() | nil) ::
          {:ok, [{pos_integer(), [{pos_integer(), non_neg_integer()}]}]} | {:error, term()}
  def compile(%__MODULE__{ops: rev_ops}, topo \\ nil) do
    ops = Enum.reverse(rev_ops)

    resolved =
      Enum.reduce_while(ops, {:ok, %{}}, fn {obj_id, prop_ref, raw_val}, {:ok, acc} ->
        case resolve_op(obj_id, prop_ref, raw_val, topo) do
          {:ok, prop_id, u64_val} ->
            obj_map = acc |> Map.get(obj_id, %{}) |> Map.put(prop_id, u64_val)
            {:cont, {:ok, Map.put(acc, obj_id, obj_map)}}

          {:error, _} = err ->
            {:halt, err}
        end
      end)

    case resolved do
      {:ok, by_obj} ->
        grouped =
          by_obj
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {obj_id, prop_map} ->
            {obj_id, prop_map |> Enum.sort_by(&elem(&1, 0))}
          end)

        {:ok, grouped}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Encodes commit option flags into the Linux `DRM_MODE_ATOMIC_*` bitmask.
  """
  @spec encode_flags(keyword()) :: non_neg_integer()
  def encode_flags(opts) do
    0
    |> maybe_flag(Keyword.get(opts, :page_flip_event, false), @flag_page_flip_event)
    |> maybe_flag(Keyword.get(opts, :async_flip, false), @flag_page_flip_async)
    |> maybe_flag(Keyword.get(opts, :test_only, false), @flag_test_only)
    |> maybe_flag(Keyword.get(opts, :nonblock, false), @flag_nonblock)
    |> maybe_flag(Keyword.get(opts, :allow_modeset, false), @flag_allow_modeset)
  end

  @doc """
  Commits the atomic request to `dev`.

  ## Options
    * `:topology` - `%Phosphor.Topology{}` used to resolve string property names; if omitted
      and string property names are present, `Phosphor.Topology.inspect(dev, probe: false)`
      is queried automatically.
    * `:allow_modeset` - set `DRM_MODE_ATOMIC_ALLOW_MODESET` (default: `false`)
    * `:test_only` - set `DRM_MODE_ATOMIC_TEST_ONLY` (default: `false`)
    * `:nonblock` - set `DRM_MODE_ATOMIC_NONBLOCK` (default: `false`)
    * `:page_flip_event` - set `DRM_MODE_PAGE_FLIP_EVENT` (default: `false`)
    * `:async_flip` - set `DRM_MODE_PAGE_FLIP_ASYNC` (default: `false`)
    * `:user_data` - unsigned 64-bit value echoed in flip completion events (default: `0`)
    * `:keep_blobs` - if `true`, do not destroy `owned_blobs` after commit (default: `false`)
  """
  @spec commit(t(), Device.t(), keyword()) :: :ok | {:error, term()}
  def commit(%__MODULE__{owned_blobs: blobs} = req, %Device{ref: dev_ref} = dev, opts \\ []) do
    flags = encode_flags(opts)
    user_data = Keyword.get(opts, :user_data, 0)
    keep_blobs = Keyword.get(opts, :keep_blobs, false)

    result =
      with {:ok, topo} <- ensure_topology(req, dev, Keyword.get(opts, :topology)),
           {:ok, grouped} <- compile(req, topo) do
        NIF.device_atomic_commit(dev_ref, grouped, flags, user_data)
      end

    unless keep_blobs do
      Enum.each(blobs, &Device.destroy_blob(dev, &1))
    end

    result
  end

  @doc """
  Validates an atomic request with `DRM_MODE_ATOMIC_TEST_ONLY` without altering hardware state.
  """
  @spec test(t(), Device.t(), keyword()) :: :ok | {:error, term()}
  def test(%__MODULE__{} = req, %Device{} = dev, opts \\ []) do
    commit(req, dev, Keyword.put(opts, :test_only, true))
  end

  defp ensure_topology(%__MODULE__{ops: ops}, dev, nil) do
    needs_names = Enum.any?(ops, fn {_obj, prop, _val} -> is_binary(prop) end)

    if needs_names do
      Topology.inspect(dev, probe: false)
    else
      {:ok, nil}
    end
  end

  defp ensure_topology(_req, _dev, %Topology{} = topo), do: {:ok, topo}

  defp resolve_op(_obj_id, prop_id, val, _topo) when is_integer(prop_id) and prop_id > 0 do
    case coerce_raw_val(val) do
      {:ok, u64} -> {:ok, prop_id, u64}
      {:error, _} = err -> err
    end
  end

  defp resolve_op(obj_id, prop_name, val, %Topology{} = topo) when is_binary(prop_name) do
    with {:ok, %Property{id: prop_id} = prop} <- Topology.get_property(topo, obj_id, prop_name),
         {:ok, u64} <- Property.resolve_value(prop, val) do
      {:ok, prop_id, u64}
    else
      {:error, :property_not_found} -> {:error, {:property_not_found, obj_id, prop_name}}
      {:error, _} = err -> err
    end
  end

  defp resolve_op(obj_id, prop_name, _val, nil) when is_binary(prop_name) do
    {:error, {:topology_required_for_property_name, obj_id, prop_name}}
  end

  defp coerce_raw_val(true), do: {:ok, 1}
  defp coerce_raw_val(false), do: {:ok, 0}
  defp coerce_raw_val(v) when is_integer(v) and v >= 0, do: {:ok, v}
  defp coerce_raw_val(v) when is_integer(v), do: {:ok, v &&& 0xFFFFFFFFFFFFFFFF}
  defp coerce_raw_val(other), do: {:error, {:invalid_raw_property_value, other}}

  defp maybe_put(req, _obj_id, _prop, nil), do: req
  defp maybe_put(req, obj_id, prop, val), do: set_property(req, obj_id, prop, val)

  defp maybe_put_fp16(req, _obj_id, _prop, nil), do: req

  defp maybe_put_fp16(req, obj_id, prop, px) when is_integer(px) and px >= 0 do
    set_property(req, obj_id, prop, px <<< 16)
  end

  defp maybe_flag(acc, true, bit), do: acc ||| bit
  defp maybe_flag(acc, false, _bit), do: acc
end
