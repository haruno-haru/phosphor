defmodule Phosphor.Atomic do
  @moduledoc """
  Pure functional builder and executor for Linux DRM atomic commits (`DRM_IOCTL_MODE_ATOMIC`).

  All builder helpers (`set_property/4`, `set_property_blob/4`, `set_connector/3`,
  `set_crtc/3`, `set_mode/3`, `set_plane/3`, `set_pipeline/3`, `disable_plane/2`)
  accumulate pure data without performing kernel side effects. Deferred blobs
  (such as mode timings and HDR metadata) are materialized in the kernel during
  `test/3` or `commit/3` and always cleaned up in a `try ... after` block, so
  `test/3` followed by `commit/3` works cleanly without leaking or destroying blobs.
  """

  import Bitwise

  alias Phosphor.{Buffer, Connector, CRTC, Device, Mode, NIF, Plane, Property, Topology}

  @flag_page_flip_event 0x01
  @flag_page_flip_async 0x02
  @flag_test_only 0x0100
  @flag_nonblock 0x0200
  @flag_allow_modeset 0x0400

  @u64_max 0xFFFFFFFFFFFFFFFF
  @i64_min -0x8000000000000000
  @i64_max 0x7FFFFFFFFFFFFFFF

  defstruct ops: [], owned_blobs: []

  @type object_ref :: pos_integer() | Connector.t() | CRTC.t() | Plane.t()
  @type prop_ref :: pos_integer() | String.t()
  @type prop_value :: integer() | boolean() | String.t() | [String.t()] | {:blob, binary()}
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
  Adds a property mutation `{object, prop_id_or_name, value}` to the request.

  `object` may be a positive object ID or a `%Connector{}`, `%CRTC{}`, or `%Plane{}` struct.
  Later mutations to the same `{object_id, prop}` override earlier ones when committed.
  """
  @spec set_property(t(), object_ref(), prop_ref(), prop_value()) :: t()
  def set_property(%__MODULE__{ops: ops} = req, object, prop, value) do
    obj_id = object_id!(object)
    %{req | ops: [{obj_id, prop, value} | ops]}
  end

  @doc """
  Queues a deferred binary property blob mutation on `{object, prop}`.

  The kernel blob is created via `DRM_IOCTL_MODE_CREATEPROPBLOB` when `test/3`
  or `commit/3` executes and destroyed automatically afterward.
  """
  @spec set_property_blob(t(), object_ref(), prop_ref(), binary()) :: t()
  def set_property_blob(%__MODULE__{} = req, object, prop, blob_binary)
      when is_binary(blob_binary) do
    set_property(req, object, prop, {:blob, blob_binary})
  end

  @doc """
  Registers an externally created kernel blob ID to be destroyed after `commit/3` finishes.

  `test/3` preserves tracked external blobs by default (`keep_blobs: true`) so a subsequent
  `commit/3` can reuse them.
  """
  @spec track_blob(t(), pos_integer()) :: t()
  def track_blob(%__MODULE__{owned_blobs: blobs} = req, blob_id)
      when is_integer(blob_id) and blob_id > 0 do
    %{req | owned_blobs: [blob_id | blobs]}
  end

  @doc """
  Configures a connector's `CRTC_ID` property (`nil` or `0` disables the connector).

  ## Options
    * `:crtc` - `%Phosphor.CRTC{}` or `nil`
    * `:crtc_id` - integer CRTC ID or `0`
  """
  @spec set_connector(t(), Connector.t() | pos_integer(), keyword()) :: t()
  def set_connector(%__MODULE__{} = req, connector, opts) do
    conn_id = object_id!(connector)

    cond do
      Keyword.has_key?(opts, :crtc) ->
        set_property(req, conn_id, "CRTC_ID", crtc_id_value(Keyword.get(opts, :crtc)))

      Keyword.has_key?(opts, :crtc_id) ->
        set_property(req, conn_id, "CRTC_ID", crtc_id_value(Keyword.get(opts, :crtc_id)))

      true ->
        req
    end
  end

  @doc """
  Configures a CRTC's `ACTIVE` and/or `MODE_ID` properties.

  ## Options
    * `:active` - boolean (`true` or `false`)
    * `:mode_id` - integer mode blob ID (`0` clears mode)
    * `:mode` - `%Phosphor.Mode{}` (queues a deferred mode blob on `"MODE_ID"`)
  """
  @spec set_crtc(t(), CRTC.t() | pos_integer(), keyword()) :: t()
  def set_crtc(%__MODULE__{} = req, crtc, opts) do
    crtc_id = object_id!(crtc)

    req =
      case Keyword.get(opts, :mode) do
        %Mode{} = mode -> set_property_blob(req, crtc_id, "MODE_ID", Mode.to_blob(mode))
        nil -> maybe_put(req, crtc_id, "MODE_ID", Keyword.get(opts, :mode_id))
      end

    maybe_put(req, crtc_id, "ACTIVE", Keyword.get(opts, :active))
  end

  @doc """
  Queues a deferred mode blob for `mode` on `crtc`'s `"MODE_ID"` property and sets
  `"ACTIVE"` to `true`.

  Pure and pipeable: does not perform any kernel ioctl until `test/3` or `commit/3`.
  """
  @spec set_mode(t(), CRTC.t() | pos_integer(), Mode.t()) :: t()
  def set_mode(%__MODULE__{} = req, crtc, %Mode{} = mode) do
    crtc_id = object_id!(crtc)

    req
    |> set_property_blob(crtc_id, "MODE_ID", Mode.to_blob(mode))
    |> set_property(crtc_id, "ACTIVE", true)
  end

  @doc """
  Configures a plane's framebuffer, CRTC attachment, and source/destination rectangles.

  Source coordinates (`:src_x`, `:src_y`, `:src_w`, `:src_h`) are given in whole
  pixels and automatically converted to DRM's 16.16 fixed-point format.

  Passing `:buffer` (`%Phosphor.Buffer{}`) automatically populates `:fb_id` and
  defaults `:src_w`/`:src_h` and `:crtc_w`/`:crtc_h` to the buffer dimensions.
  Accepts either `:crtc` (`%Phosphor.CRTC{}` or `nil`) or `:crtc_id`.
  """
  @spec set_plane(t(), Plane.t() | pos_integer(), keyword()) :: t()
  def set_plane(%__MODULE__{} = req, plane, opts) do
    plane_id = object_id!(plane)

    opts =
      case Keyword.fetch(opts, :crtc) do
        {:ok, c} -> Keyword.put_new(opts, :crtc_id, crtc_id_value(c))
        :error -> opts
      end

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

        other ->
          raise ArgumentError,
                "expected :buffer to be %Phosphor.Buffer{} or nil, got: #{inspect(other)}"
      end

    req
    |> maybe_put(plane_id, "FB_ID", Keyword.get(opts, :fb_id))
    |> maybe_put(plane_id, "CRTC_ID", maybe_crtc_id_opt(Keyword.get(opts, :crtc_id)))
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
  Configures a connector, CRTC, and plane together from a pipeline map returned by
  `Phosphor.Topology.pick_pipeline/2`.

  ## Options
    * `:mode` - optional `%Phosphor.Mode{}` to set on `crtc`
    * `:buffer` - optional `%Phosphor.Buffer{}` to present on `plane`
    * any additional plane geometry options (`:src_x`, `:crtc_w`, etc.)
  """
  @spec set_pipeline(
          t(),
          %{
            connector: Connector.t() | pos_integer(),
            crtc: CRTC.t() | pos_integer(),
            plane: Plane.t() | pos_integer()
          },
          keyword()
        ) :: t()
  def set_pipeline(%__MODULE__{} = req, %{connector: conn, crtc: crtc, plane: plane}, opts \\ []) do
    {mode, plane_opts} = Keyword.pop(opts, :mode)

    req = set_connector(req, conn, crtc: crtc)
    req = if mode, do: set_mode(req, crtc, mode), else: req

    if Keyword.has_key?(plane_opts, :buffer) or Keyword.has_key?(plane_opts, :fb_id) do
      set_plane(req, plane, Keyword.put_new(plane_opts, :crtc, crtc))
    else
      req
    end
  end

  @doc """
  Disables a plane by setting `FB_ID = 0` and `CRTC_ID = 0`.
  """
  @spec disable_plane(t(), Plane.t() | pos_integer()) :: t()
  def disable_plane(%__MODULE__{} = req, plane) do
    set_plane(req, plane, fb_id: 0, crtc_id: 0)
  end

  @doc """
  Compiles the queued property mutations into grouped `{obj_id, [{prop_id, u64_val}]}`
  tuples using a `%Phosphor.Topology{}`, `%Phosphor.Device{}`, or property cache map
  (usable offline in unit tests).

  Note: deferred `{:blob, binary}` entries require `commit/3` or `test/3` to allocate
  kernel blob IDs unless replaced prior to compilation.
  """
  @spec compile(t(), Topology.t() | Device.t() | Device.property_cache() | nil) ::
          {:ok, [{pos_integer(), [{pos_integer(), non_neg_integer()}]}]} | {:error, term()}
  def compile(%__MODULE__{ops: rev_ops}, prop_source \\ nil) do
    prop_map = normalize_prop_source(prop_source)
    ops = Enum.reverse(rev_ops)

    resolved =
      Enum.reduce_while(ops, {:ok, %{}}, fn {obj_id, prop_ref, raw_val}, {:ok, acc} ->
        case resolve_op(obj_id, prop_ref, raw_val, prop_map) do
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
          |> Enum.map(fn {obj_id, obj_prop_map} ->
            {obj_id, obj_prop_map |> Enum.sort_by(&elem(&1, 0))}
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

  Property names are resolved from `:topology` when provided, otherwise from
  `dev.properties` (preloaded once at `Phosphor.Device.open/2` for zero-ioctl
  60 FPS commits), falling back to `Phosphor.Topology.fetch_property_cache/1`.

  Deferred `{:blob, binary}` entries are materialized in the kernel right before
  `DRM_IOCTL_MODE_ATOMIC` and destroyed unconditionally in `after`, preventing
  kernel blob leaks even if commit fails.

  ## Options
    * `:topology` - optional `%Phosphor.Topology{}` property source
    * `:allow_modeset` - set `DRM_MODE_ATOMIC_ALLOW_MODESET` (default: `false`)
    * `:test_only` - set `DRM_MODE_ATOMIC_TEST_ONLY` (default: `false`)
    * `:nonblock` - set `DRM_MODE_ATOMIC_NONBLOCK` (default: `false`)
    * `:page_flip_event` - set `DRM_MODE_PAGE_FLIP_EVENT` (default: `false`)
    * `:async_flip` - set `DRM_MODE_PAGE_FLIP_ASYNC` (default: `false`)
    * `:user_data` - unsigned 64-bit value echoed in flip completion events (default: `0`)
    * `:keep_blobs` - if `true`, do not destroy explicitly `track_blob/2` IDs after commit (default: `false`)
  """
  @spec commit(t(), Device.t(), keyword()) :: :ok | {:error, term()}
  def commit(%__MODULE__{owned_blobs: owned_blobs} = req, %Device{ref: dev_ref} = dev, opts \\ []) do
    flags = encode_flags(opts)
    user_data = Keyword.get(opts, :user_data, 0)
    keep_blobs = Keyword.get(opts, :keep_blobs, false)

    if not (is_integer(user_data) and user_data >= 0 and user_data <= @u64_max) do
      {:error, {:invalid_user_data, user_data}}
    else
      with {:ok, prop_map} <- ensure_prop_map(req, dev, Keyword.get(opts, :topology)) do
        {mat_res, created_blobs} = materialize_deferred_blobs(req, dev)

        try do
          with {:ok, materialized_req} <- mat_res,
               {:ok, grouped} <- compile(materialized_req, prop_map) do
            NIF.device_atomic_commit(dev_ref, grouped, flags, user_data)
          end
        after
          Enum.each(created_blobs, &Device.destroy_blob(dev, &1))

          unless keep_blobs do
            Enum.each(owned_blobs, &Device.destroy_blob(dev, &1))
          end
        end
      end
    end
  end

  @doc """
  Validates an atomic request with `DRM_MODE_ATOMIC_TEST_ONLY` without altering hardware state.

  Safe to call before `commit/3`: deferred blobs are re-materialized cleanly on
  subsequent `commit/3`, and any explicitly tracked blobs default to `keep_blobs: true`.
  """
  @spec test(t(), Device.t(), keyword()) :: :ok | {:error, term()}
  def test(%__MODULE__{} = req, %Device{} = dev, opts \\ []) do
    test_opts =
      opts
      |> Keyword.put(:test_only, true)
      |> Keyword.put_new(:keep_blobs, true)

    commit(req, dev, test_opts)
  end

  defp materialize_deferred_blobs(%__MODULE__{ops: rev_ops} = req, dev) do
    # Only allocate blobs for effective (last-write-wins) ops to avoid unused blobs
    dedup_ops =
      rev_ops
      |> Enum.reduce({[], MapSet.new()}, fn {obj_id, prop_ref, _val} = op, {acc, seen} ->
        key = {obj_id, prop_ref}

        if MapSet.member?(seen, key) do
          {acc, seen}
        else
          {[op | acc], MapSet.put(seen, key)}
        end
      end)
      |> elem(0)

    Enum.reduce_while(dedup_ops, {{:ok, []}, []}, fn
      {obj_id, prop_ref, {:blob, bin}}, {{:ok, acc}, created} ->
        case Device.create_blob(dev, bin) do
          {:ok, blob_id} ->
            {:cont, {{:ok, [{obj_id, prop_ref, blob_id} | acc]}, [blob_id | created]}}

          {:error, _} = err ->
            {:halt, {err, created}}
        end

      op, {{:ok, acc}, created} ->
        {:cont, {{:ok, [op | acc]}, created}}
    end)
    |> case do
      {{:ok, mat_rev_ops}, created} ->
        {{:ok, %{req | ops: mat_rev_ops}}, created}

      {{:error, _} = err, created} ->
        {err, created}
    end
  end

  defp ensure_prop_map(%__MODULE__{ops: ops}, dev, nil) do
    needs_names = Enum.any?(ops, fn {_obj, prop, _val} -> is_binary(prop) end)

    cond do
      not needs_names ->
        {:ok, nil}

      map_size(dev.properties) > 0 ->
        {:ok, dev.properties}

      true ->
        Topology.fetch_property_cache(dev)
    end
  end

  defp ensure_prop_map(_req, _dev, %Topology{object_properties: obj_props}), do: {:ok, obj_props}
  defp ensure_prop_map(_req, _dev, obj_props) when is_map(obj_props), do: {:ok, obj_props}

  defp normalize_prop_source(nil), do: nil
  defp normalize_prop_source(%Topology{object_properties: m}), do: m
  defp normalize_prop_source(%Device{properties: m}), do: m
  defp normalize_prop_source(m) when is_map(m), do: m

  defp resolve_op(obj_id, prop_ref, {:blob, _bin}, _prop_map) do
    {:error, {:unmaterialized_blob, obj_id, prop_ref}}
  end

  defp resolve_op(_obj_id, prop_id, val, _prop_map) when is_integer(prop_id) and prop_id > 0 do
    case coerce_raw_val(val) do
      {:ok, u64} -> {:ok, prop_id, u64}
      {:error, _} = err -> err
    end
  end

  defp resolve_op(obj_id, prop_name, val, prop_map)
       when is_binary(prop_name) and is_map(prop_map) do
    with {:ok, %Property{id: prop_id} = prop} <-
           Topology.get_property(prop_map, obj_id, prop_name),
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
  defp coerce_raw_val(v) when is_integer(v) and v >= 0 and v <= @u64_max, do: {:ok, v}

  defp coerce_raw_val(v) when is_integer(v) and v >= @i64_min and v <= @i64_max do
    {:ok, v &&& @u64_max}
  end

  defp coerce_raw_val(other), do: {:error, {:invalid_raw_property_value, other}}

  defp object_id!(id) when is_integer(id) and id > 0, do: id
  defp object_id!(%Connector{id: id}), do: id
  defp object_id!(%CRTC{id: id}), do: id
  defp object_id!(%Plane{id: id}), do: id

  defp object_id!(other),
    do: raise(ArgumentError, "expected KMS object struct or positive ID, got: #{inspect(other)}")

  defp crtc_id_value(nil), do: 0
  defp crtc_id_value(%CRTC{id: id}), do: id
  defp crtc_id_value(id) when is_integer(id) and id >= 0, do: id
  defp crtc_id_value(other), do: raise(ArgumentError, "invalid CRTC reference: #{inspect(other)}")

  defp maybe_crtc_id_opt(nil), do: nil
  defp maybe_crtc_id_opt(val), do: crtc_id_value(val)

  defp maybe_put(req, _obj_id, _prop, nil), do: req
  defp maybe_put(req, obj_id, prop, val), do: set_property(req, obj_id, prop, val)

  defp maybe_put_fp16(req, _obj_id, _prop, nil), do: req

  defp maybe_put_fp16(req, obj_id, prop, px) when is_integer(px) and px >= 0 and px <= 0xFFFF do
    set_property(req, obj_id, prop, px <<< 16)
  end

  defp maybe_put_fp16(_req, _obj_id, prop, px) do
    raise ArgumentError, "invalid 16.16 source coordinate for #{prop}: #{inspect(px)}"
  end

  defp maybe_flag(acc, true, bit), do: acc ||| bit
  defp maybe_flag(acc, false, _bit), do: acc

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Atomic{ops: ops, owned_blobs: blobs}, _opts) do
      deferred_count = Enum.count(ops, fn {_, _, v} -> match?({:blob, _}, v) end)

      concat([
        "#Phosphor.Atomic<ops=",
        to_string(length(ops)),
        " deferred_blobs=",
        to_string(deferred_count),
        " tracked_blobs=",
        to_string(length(blobs)),
        ">"
      ])
    end
  end
end
