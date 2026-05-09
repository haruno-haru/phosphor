defmodule Phosphor.Buffer do
  @moduledoc """
  DRM KMS framebuffer backed by either a CPU-mapped dumb buffer or an imported
  zero-copy DMA-BUF (`PRIME`).

  Both buffer kinds automatically release their kernel framebuffer (`RMFB`),
  `munmap`, and GEM handles via NIF resource destructors on garbage collection,
  and also support deterministic cleanup via `destroy/1`.
  """

  alias Phosphor.{Device, FourCC, NIF}

  @drm_mode_fb_modifiers 0x02

  @enforce_keys [:ref, :fb_id, :handle, :width, :height, :pitch, :fourcc, :kind]
  defstruct [:ref, :fb_id, :handle, :width, :height, :pitch, :size, :fourcc, :kind]

  @type t :: %__MODULE__{
          ref: reference(),
          fb_id: pos_integer(),
          handle: pos_integer(),
          width: pos_integer(),
          height: pos_integer(),
          pitch: pos_integer(),
          size: non_neg_integer() | nil,
          fourcc: String.t(),
          kind: :dumb | :dmabuf
        }

  @type dmabuf_plane :: %{
          required(:fd) => integer(),
          required(:pitch) => pos_integer(),
          optional(:offset) => non_neg_integer(),
          optional(:modifier) => non_neg_integer()
        }

  @doc """
  Allocates a CPU-mapped DRM dumb buffer and registers a KMS framebuffer (`ADDFB2`).

  ## Options
    * `:fourcc` - pixel format string or integer code (default: `"XR24"`)
    * `:bpp` - explicit bits per pixel (inferred from `:fourcc` when omitted)
  """
  @spec create_dumb(Device.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def create_dumb(%Device{ref: dev_ref}, width, height, opts \\ [])
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    fourcc_opt = Keyword.get(opts, :fourcc, "XR24")
    fourcc_code = FourCC.encode(fourcc_opt)
    fourcc_name = FourCC.decode(fourcc_code)

    bpp_res =
      case Keyword.get(opts, :bpp) do
        nil -> FourCC.bpp(fourcc_name)
        bits when is_integer(bits) -> {:ok, bits}
      end

    with {:ok, bpp} <- bpp_res,
         {:ok, {buf_ref, fb_id, handle, pitch, size}} <-
           NIF.buffer_create_dumb(dev_ref, width, height, fourcc_code, bpp) do
      {:ok,
       %__MODULE__{
         ref: buf_ref,
         fb_id: fb_id,
         handle: handle,
         width: width,
         height: height,
         pitch: pitch,
         size: size,
         fourcc: fourcc_name,
         kind: :dumb
       }}
    end
  end

  @doc """
  Imports one or more DMA-BUF file descriptors via `PRIME_FD_TO_HANDLE` and
  registers a zero-copy KMS framebuffer (`ADDFB2`).

  ## Options
    * `:fourcc` - pixel format string or integer code (required)
    * `:planes` - list of 1..4 plane maps `%{fd: fd, pitch: pitch, offset: 0, modifier: 0}` (required)
    * `:modifiers` - set `DRM_MODE_FB_MODIFIERS` flag (default: `true` if any plane specifies a non-zero `:modifier`, otherwise `false`)
  """
  @spec import_dmabuf(Device.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def import_dmabuf(%Device{ref: dev_ref}, width, height, opts)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    fourcc_opt = Keyword.fetch!(opts, :fourcc)
    planes = Keyword.fetch!(opts, :planes)
    fourcc_code = FourCC.encode(fourcc_opt)
    fourcc_name = FourCC.decode(fourcc_code)

    has_modifier =
      Keyword.get_lazy(opts, :modifiers, fn ->
        Enum.any?(planes, &(Map.get(&1, :modifier, 0) != 0))
      end)

    fb_flags = if has_modifier, do: @drm_mode_fb_modifiers, else: 0

    plane_tuples =
      Enum.map(planes, fn p ->
        {
          Map.fetch!(p, :fd),
          Map.fetch!(p, :pitch),
          Map.get(p, :offset, 0),
          Map.get(p, :modifier, 0)
        }
      end)

    case NIF.buffer_import_dmabuf(dev_ref, width, height, fourcc_code, plane_tuples, fb_flags) do
      {:ok, {buf_ref, fb_id, handle}} ->
        first_pitch = planes |> List.first() |> Map.fetch!(:pitch)

        {:ok,
         %__MODULE__{
           ref: buf_ref,
           fb_id: fb_id,
           handle: handle,
           width: width,
           height: height,
           pitch: first_pitch,
           size: nil,
           fourcc: fourcc_name,
           kind: :dmabuf
         }}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Exports a buffer's primary GEM handle as a shareable DMA-BUF file descriptor
  (`DRM_IOCTL_PRIME_HANDLE_TO_FD`, `O_CLOEXEC | O_RDWR`).

  Close the returned descriptor with `close_dmabuf_fd/1` when finished.
  """
  @spec export_dmabuf(Device.t(), t()) :: {:ok, integer()} | {:error, term()}
  def export_dmabuf(%Device{ref: dev_ref}, %__MODULE__{ref: buf_ref}) do
    NIF.buffer_export_dmabuf(dev_ref, buf_ref)
  end

  @doc """
  Closes a DMA-BUF file descriptor returned by `export_dmabuf/2`.
  """
  @spec close_dmabuf_fd(integer()) :: :ok | {:error, term()}
  def close_dmabuf_fd(fd) when is_integer(fd), do: NIF.close_fd(fd)

  @doc """
  Writes raw pixel bytes directly into a mapped dumb buffer at `offset`.
  """
  @spec write(t(), iodata(), non_neg_integer()) :: :ok | {:error, term()}
  def write(%__MODULE__{ref: buf_ref}, data, offset \\ 0)
      when is_integer(offset) and offset >= 0 do
    NIF.buffer_write(buf_ref, offset, data)
  end

  @doc """
  Reads `length` bytes back from a mapped dumb buffer starting at `offset`.
  """
  @spec read(t(), non_neg_integer(), non_neg_integer()) :: {:ok, binary()} | {:error, term()}
  def read(%__MODULE__{ref: buf_ref}, offset, length)
      when is_integer(offset) and offset >= 0 and is_integer(length) and length >= 0 do
    NIF.buffer_read(buf_ref, offset, length)
  end

  @doc """
  Fills a rectangle `{x, y, w, h}` in a mapped dumb buffer with the packed pixel value.
  """
  @spec fill_rect(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          :ok | {:error, term()}
  def fill_rect(%__MODULE__{ref: buf_ref}, x, y, w, h, pixel) do
    NIF.buffer_fill_rect(buf_ref, x, y, w, h, pixel)
  end

  @doc """
  Fills a mapped dumb buffer with a full-frame SMPTE color-bar, 10-bit gray ramp,
  and black/white/RGB reference test pattern.
  """
  @spec fill_smpte(t()) :: :ok | {:error, term()}
  def fill_smpte(%__MODULE__{ref: buf_ref}), do: NIF.buffer_fill_smpte(buf_ref)

  @doc """
  Explicitly unmaps and destroys the framebuffer and GEM handle. Safe to call multiple times.
  """
  @spec destroy(t()) :: :ok
  def destroy(%__MODULE__{ref: buf_ref}), do: NIF.buffer_destroy(buf_ref)
end
