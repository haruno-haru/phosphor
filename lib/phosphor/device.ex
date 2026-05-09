defmodule Phosphor.Device do
  @moduledoc """
  Handle to an open Linux DRM KMS device node (e.g. `/dev/dri/card0`).

  Wraps the underlying NIF resource with driver version info, capability queries,
  property blob management, VBlank synchronization, and asynchronous DRM event
  selection via `enif_select`.
  """

  import Bitwise
  alias Phosphor.NIF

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
  defstruct [:ref, :path, :driver]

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

  @type t :: %__MODULE__{
          ref: reference(),
          path: String.t(),
          driver: driver_info()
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
  """
  @spec open(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(path \\ "/dev/dri/card0", opts \\ []) when is_binary(path) do
    if NIF.loaded?() do
      universal_planes = Keyword.get(opts, :universal_planes, true)
      atomic = Keyword.get(opts, :atomic, true)

      case NIF.device_open(path, universal_planes, atomic) do
        {:ok, {ref, driver}} ->
          {:ok, %__MODULE__{ref: ref, path: path, driver: driver}}

        {:error, _} = err ->
          err
      end
    else
      {:error, :nif_not_loaded}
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

  @doc """
  Reads a kernel property blob (such as EDID or `MODE_ID`) by its blob ID.
  """
  @spec get_blob(t(), pos_integer()) :: {:ok, binary()} | {:error, term()}
  def get_blob(%__MODULE__{ref: ref}, blob_id) when is_integer(blob_id) and blob_id > 0 do
    NIF.device_get_blob(ref, blob_id)
  end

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

  @doc """
  Waits synchronously for a VBlank interval on a CRTC.

  ## Options
    * `:crtc_index` - zero-based CRTC index in resources list (default: `0`)
    * `:sequence` - relative or absolute VBlank count (default: `1`)
    * `:mode` - `:relative` (default) or `:absolute`
    * `:next_on_miss` - if `true`, wait for the next VBlank when missed (default: `false`)
  """
  @spec wait_vblank(t(), keyword()) ::
          {:ok, %{sequence: non_neg_integer(), timestamp_ns: non_neg_integer()}}
          | {:error, term()}
  def wait_vblank(%__MODULE__{ref: ref}, opts \\ []) do
    crtc_index = Keyword.get(opts, :crtc_index, 0)
    sequence = Keyword.get(opts, :sequence, 1)
    mode = Keyword.get(opts, :mode, :relative)
    next_on_miss = Keyword.get(opts, :next_on_miss, false)

    base = if mode == :absolute, do: @vblank_absolute, else: @vblank_relative
    high_crtc = crtc_index <<< @vblank_high_crtc_shift &&& @vblank_high_crtc_mask
    miss = if next_on_miss, do: @vblank_nextonmiss, else: 0

    NIF.device_wait_vblank(ref, base ||| high_crtc ||| miss, sequence)
  end

  @doc """
  Arms asynchronous input notification on the DRM file descriptor via `enif_select`.

  When a page-flip or VBlank event becomes readable, the calling process receives:

      {:select, dev.ref, :phosphor_drm_read, :ready_input}

  Call `read_events/1` to drain events, and call `select_events/1` again to re-arm.
  """
  @spec select_events(t()) :: :ok | {:error, term()}
  def select_events(%__MODULE__{ref: ref}), do: NIF.device_select_events(ref)

  @doc """
  Reads all currently queued DRM events from the non-blocking device file descriptor.
  """
  @spec read_events(t()) :: {:ok, [drm_event()]} | {:error, term()}
  def read_events(%__MODULE__{ref: ref}), do: NIF.device_read_events(ref)

  @doc """
  Waits up to `timeout_ms` for at least one DRM event (such as `:flip_complete`).
  """
  @spec wait_events(t(), timeout()) :: {:ok, [drm_event()]} | {:error, :timeout | term()}
  def wait_events(%__MODULE__{ref: ref} = dev, timeout_ms \\ 1_000) do
    case read_events(dev) do
      {:ok, [_ | _] = events} ->
        {:ok, events}

      {:ok, []} ->
        with :ok <- select_events(dev) do
          receive do
            {:select, ^ref, :phosphor_drm_read, :ready_input} ->
              read_events(dev)
          after
            timeout_ms -> {:error, :timeout}
          end
        end

      {:error, _} = err ->
        err
    end
  end
end
