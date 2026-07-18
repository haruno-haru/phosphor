defmodule Phosphor.Device do
  @moduledoc """
  Handle to an open Linux DRM KMS device node (e.g. `/dev/dri/card0`).

  Wraps the underlying NIF resource with driver version info, cached property
  metadata for zero-ioctl atomic property lookups, capability queries, property
  blob management, VBlank synchronization, and asynchronous DRM event selection
  via `enif_select`.
  """

  import Bitwise
  alias Phosphor.{CRTC, NIF, Property, Topology}

  @cap_ids %{
    dumb_buffer: 0x01,
    vblank_high_crtc: 0x02,
    dumb_preferred_depth: 0x03,
    dumb_prefer_shadow: 0x04,
    prime: 0x05,
    timestamp_monotonic: 0x06,
    async_page_flip: 0x07,
    cursor_width: 0x08,
    cursor_height: 0x09,
    addfb2_modifiers: 0x10,
    page_flip_target: 0x11,
    crtc_in_vblank_event: 0x12,
    syncobj: 0x13,
    atomic_async_page_flip: 0x15
  }

  @vblank_absolute 0x00000000
  @vblank_relative 0x00000001
  @vblank_high_crtc_shift 1
  @vblank_high_crtc_mask 0x0000003E
  @vblank_nextonmiss 0x10000000

  @enforce_keys [:ref, :path, :driver]
  defstruct [:ref, :path, :driver, properties: %{}]

  @type driver_info :: %{
          name: String.t(),
          date: String.t(),
          desc: String.t(),
          major: integer(),
          minor: integer(),
          patchlevel: integer(),
          universal_planes: boolean(),
          atomic: boolean()
        }

  @type property_cache :: %{optional(pos_integer()) => %{optional(String.t()) => Property.t()}}

  @type t :: %__MODULE__{
          ref: reference(),
          path: String.t(),
          driver: driver_info(),
          properties: property_cache()
        }

  @type drm_event :: %{
          required(:type) => :flip_complete | :vblank | :crtc_sequence | :unknown,
          optional(:crtc_id) => non_neg_integer(),
          optional(:sequence) => non_neg_integer(),
          optional(:timestamp_ns) => integer(),
          optional(:user_data) => non_neg_integer(),
          optional(:raw_type) => non_neg_integer()
        }

  @doc """
  Opens a DRM device node such as `"/dev/dri/card0"`.

  ## Options
    * `:universal_planes` - request `DRM_CLIENT_CAP_UNIVERSAL_PLANES` (default: `true`)
    * `:atomic` - request `DRM_CLIENT_CAP_ATOMIC` (default: `true`)
    * `:cache_properties` - preload KMS object property metadata once without EDID probing
      for O(1) property lookup in `Phosphor.Atomic.commit/3` (default: `true`)
  """
  @spec open(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(path \\ "/dev/dri/card0", opts \\ []) when is_binary(path) do
    if NIF.loaded?() do
      universal_planes = Keyword.get(opts, :universal_planes, true)
      atomic = Keyword.get(opts, :atomic, true)
      cache_props = Keyword.get(opts, :cache_properties, true)

      case NIF.device_open(path, universal_planes, atomic) do
        {:ok, {ref, driver}} ->
          dev = %__MODULE__{ref: ref, path: path, driver: driver}

          if cache_props do
            case Topology.fetch_property_cache(dev) do
              {:ok, prop_cache} -> {:ok, %{dev | properties: prop_cache}}
              {:error, _} -> {:ok, dev}
            end
          else
            {:ok, dev}
          end

        {:error, _} = err ->
          err
      end
    else
      {:error, :nif_not_loaded}
    end
  end

  @doc """
  Opens `path`, invokes `fun.(dev)`, and guarantees `close/1` is called afterward.
  """
  @spec with_device(String.t(), keyword(), (t() -> result)) :: result | {:error, term()}
        when result: var
  def with_device(path \\ "/dev/dri/card0", opts \\ [], fun)
      when is_binary(path) and is_list(opts) and is_function(fun, 1) do
    with {:ok, dev} <- open(path, opts) do
      try do
        fun.(dev)
      after
        close(dev)
      end
    end
  end

  @doc """
  Refreshes the device's cached KMS object property map (useful after hotplug changes).
  """
  @spec refresh_properties(t()) :: {:ok, t()} | {:error, term()}
  def refresh_properties(%__MODULE__{} = dev) do
    with {:ok, prop_cache} <- Topology.fetch_property_cache(dev) do
      {:ok, %{dev | properties: prop_cache}}
    end
  end

  @doc """
  Closes an open DRM device explicitly. Safe to call multiple times.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{ref: ref}), do: NIF.device_close(ref)

  @doc """
  Acquires DRM master status on the open device file descriptor.
  """
  @spec set_master(t()) :: :ok | {:error, term()}
  def set_master(%__MODULE__{ref: ref}), do: NIF.device_set_master(ref)

  @doc """
  Drops DRM master status so another client can acquire the display.
  """
  @spec drop_master(t()) :: :ok | {:error, term()}
  def drop_master(%__MODULE__{ref: ref}), do: NIF.device_drop_master(ref)

  @doc """
  Queries a DRM capability via `DRM_IOCTL_GET_CAP`.
  """
  @spec get_cap(t(), atom() | non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def get_cap(%__MODULE__{ref: ref}, cap) when is_atom(cap) do
    case Map.fetch(@cap_ids, cap) do
      {:ok, id} -> NIF.device_get_cap(ref, id)
      :error -> {:error, {:unknown_cap, cap}}
    end
  end

  def get_cap(%__MODULE__{ref: ref}, cap_id) when is_integer(cap_id) and cap_id >= 0 do
    NIF.device_get_cap(ref, cap_id)
  end

  def get_cap(%__MODULE__{}, other), do: {:error, {:unknown_cap, other}}

  @doc """
  Reads a kernel property blob (such as EDID or `MODE_ID`) by its blob ID.
  """
  @spec get_blob(t(), pos_integer()) :: {:ok, binary()} | {:error, term()}
  def get_blob(%__MODULE__{ref: ref}, blob_id) when is_integer(blob_id) and blob_id > 0 do
    NIF.device_get_blob(ref, blob_id)
  end

  def get_blob(%__MODULE__{}, _blob_id), do: {:error, :einval}

  @doc """
  Creates a kernel property blob from raw binary data and returns its blob ID.
  """
  @spec create_blob(t(), iodata()) :: {:ok, pos_integer()} | {:error, term()}
  def create_blob(%__MODULE__{ref: ref}, data) do
    NIF.device_create_blob(ref, data)
  end

  @doc """
  Destroys a kernel property blob previously created with `create_blob/2`.
  """
  @spec destroy_blob(t(), pos_integer()) :: :ok | {:error, term()}
  def destroy_blob(%__MODULE__{ref: ref}, blob_id) when is_integer(blob_id) and blob_id > 0 do
    NIF.device_destroy_blob(ref, blob_id)
  end

  def destroy_blob(%__MODULE__{}, _blob_id), do: {:error, :einval}

  @doc """
  Waits synchronously for a VBlank interval on a CRTC.

  Accepts either `wait_vblank(dev, opts)` or `wait_vblank(dev, %Phosphor.CRTC{}, opts)`.

  ## Options
    * `:crtc` - `%Phosphor.CRTC{}` struct (preferred over `:crtc_index`)
    * `:crtc_index` - zero-based CRTC index in `0..31` (default: `0`)
    * `:sequence` - relative or absolute VBlank count (default: `1`)
    * `:mode` - `:relative` (default) or `:absolute`
    * `:next_on_miss` - if `true`, wait for the next VBlank when missed (default: `false`)
  """
  @spec wait_vblank(t(), CRTC.t() | keyword(), keyword()) ::
          {:ok, %{sequence: non_neg_integer(), timestamp_ns: non_neg_integer()}}
          | {:error, term()}
  def wait_vblank(dev, crtc_or_opts \\ [], opts \\ [])

  def wait_vblank(%__MODULE__{} = dev, %CRTC{index: idx}, opts) when is_list(opts) do
    wait_vblank(dev, Keyword.put(opts, :crtc_index, idx))
  end

  def wait_vblank(%__MODULE__{ref: ref}, opts, []) when is_list(opts) do
    crtc_index =
      case Keyword.get(opts, :crtc) do
        %CRTC{index: idx} -> idx
        nil -> Keyword.get(opts, :crtc_index, 0)
        other -> other
      end

    sequence = Keyword.get(opts, :sequence, 1)
    mode = Keyword.get(opts, :mode, :relative)
    next_on_miss = Keyword.get(opts, :next_on_miss, false)

    cond do
      not (is_integer(crtc_index) and crtc_index in 0..31) ->
        {:error, {:invalid_crtc_index, crtc_index}}

      not (is_integer(sequence) and sequence >= 0 and sequence <= 0xFFFFFFFF) ->
        {:error, {:invalid_sequence, sequence}}

      mode not in [:relative, :absolute] ->
        {:error, {:invalid_vblank_mode, mode}}

      not is_boolean(next_on_miss) ->
        {:error, {:invalid_next_on_miss, next_on_miss}}

      true ->
        base = if mode == :absolute, do: @vblank_absolute, else: @vblank_relative
        high_crtc = crtc_index <<< @vblank_high_crtc_shift &&& @vblank_high_crtc_mask
        miss = if next_on_miss, do: @vblank_nextonmiss, else: 0
        NIF.device_wait_vblank(ref, base ||| high_crtc ||| miss, sequence)
    end
  end

  @doc """
  Arms asynchronous input notification on the DRM file descriptor via `enif_select`.

  When a page-flip or VBlank event becomes readable, the calling process receives
  a notification handled cleanly by `handle_message/3`.
  """
  @spec select_events(t()) :: :ok | {:error, term()}
  def select_events(%__MODULE__{ref: ref}), do: NIF.device_select_events(ref)

  @doc """
  Cancels any armed `enif_select` notification on `dev` and flushes any stale select message
  from the calling process's mailbox.
  """
  @spec cancel_select(t()) :: :ok
  def cancel_select(%__MODULE__{ref: ref}) do
    _ = NIF.device_cancel_select(ref)
    flush_select_messages(ref)
    :ok
  end

  @doc """
  Reads currently queued DRM events from the non-blocking device file descriptor.
  """
  @spec read_events(t()) :: {:ok, [drm_event()]} | {:error, term()}
  def read_events(%__MODULE__{ref: ref}), do: NIF.device_read_events(ref)

  @doc """
  Handles an incoming Erlang message inside a `c:GenServer.handle_info/2` callback.

  When `msg` matches a DRM readability notification for `dev`, drains pending
  events, optionally re-arms `select_events/1` (`rearm: true` by default), and
  returns `{:events, events}` or `{:error, reason}`. Returns `:ignore` for
  unrelated messages.
  """
  @spec handle_message(t(), term(), keyword()) ::
          {:events, [drm_event()]} | {:error, term()} | :ignore
  def handle_message(dev, msg, opts \\ [])

  def handle_message(
        %__MODULE__{ref: ref} = dev,
        {:select, ref, :phosphor_drm_read, :ready_input},
        opts
      ) do
    rearm = Keyword.get(opts, :rearm, true)

    case read_events(dev) do
      {:ok, events} ->
        if rearm do
          case select_events(dev) do
            :ok -> {:events, events}
            {:error, reason} -> {:error, reason}
          end
        else
          {:events, events}
        end

      {:error, _} = err ->
        err
    end
  end

  def handle_message(%__MODULE__{}, _other, _opts), do: :ignore

  @doc """
  Waits up to `timeout` milliseconds (or `:infinity`) for at least one DRM event
  such as `:flip_complete`.

  Cancels `enif_select` and flushes any stale select notification on timeout so
  subsequent calls never return spurious empty lists.
  """
  @spec wait_events(t(), timeout()) :: {:ok, [drm_event()]} | {:error, :timeout | term()}
  def wait_events(%__MODULE__{} = dev, timeout \\ 1_000)
      when timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
    deadline =
      case timeout do
        :infinity -> :infinity
        ms -> System.monotonic_time(:millisecond) + ms
      end

    do_wait_events(dev, deadline)
  end

  defp do_wait_events(%__MODULE__{ref: ref} = dev, deadline) do
    case read_events(dev) do
      {:ok, [_ | _] = events} ->
        flush_select_messages(ref)
        {:ok, events}

      {:ok, []} ->
        remaining = remaining_ms(deadline)

        if remaining == 0 do
          cancel_select(dev)
          {:error, :timeout}
        else
          with :ok <- select_events(dev) do
            receive do
              {:select, ^ref, :phosphor_drm_read, :ready_input} ->
                do_wait_events(dev, deadline)
            after
              remaining ->
                cancel_select(dev)
                {:error, :timeout}
            end
          end
        end

      {:error, _} = err ->
        err
    end
  end

  defp remaining_ms(:infinity), do: :infinity

  defp remaining_ms(deadline) do
    max(0, deadline - System.monotonic_time(:millisecond))
  end

  defp flush_select_messages(ref) do
    receive do
      {:select, ^ref, :phosphor_drm_read, :ready_input} -> flush_select_messages(ref)
    after
      0 -> :ok
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.Device{path: path, driver: drv, properties: props}, _opts) do
      name = Map.get(drv, :name, "unknown")
      atomic = if Map.get(drv, :atomic, false), do: " atomic", else: ""

      concat([
        "#Phosphor.Device<",
        path,
        " driver=",
        name,
        atomic,
        " cached_objs=",
        to_string(map_size(props)),
        ">"
      ])
    end
  end
end
