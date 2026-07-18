defmodule Phosphor.Buffer do
  @moduledoc """
  DRM KMS framebuffer backed by either a CPU-mapped dumb buffer or an imported
  zero-copy DMA-BUF (`PRIME`).

  Both buffer kinds automatically release their kernel framebuffer (`RMFB`),
  `munmap`, and refcounted GEM handles via NIF resource destructors on garbage
  collection, and also support deterministic cleanup via `destroy/1`.

  Keep `%Phosphor.Buffer{}` referenced while it is actively scanned out on a
  plane, because garbage collecting an active framebuffer calls `RMFB` in the
  kernel and may disable the plane.
  """

  alias Phosphor.{Device, DmaBuf, FourCC, NIF}

  @drm_mode_fb_modifiers 0x02

  @enforce_keys [:ref, :fb_id, :handle, :width, :height, :pitch, :fourcc, :kind]
  defstruct [
    :ref,
    :fb_id,
    :handle,
    :width,
    :height,
    :pitch,
    :size,
    :fourcc,
    :kind,
    planes: []
  ]

  @type plane_info :: %{
          pitch: pos_integer(),
          offset: non_neg_integer(),
          modifier: non_neg_integer()
        }

  @type t :: %__MODULE__{
          ref: reference(),
          fb_id: pos_integer(),
          handle: pos_integer(),
          width: pos_integer(),
          height: pos_integer(),
          pitch: pos_integer(),
          size: non_neg_integer() | nil,
          fourcc: String.t(),
          kind: :dumb | :dmabuf,
          planes: [plane_info()]
        }

  @type dmabuf_plane :: %{
          required(:fd) => non_neg_integer() | DmaBuf.t(),
          required(:pitch) => pos_integer(),
          optional(:offset) => non_neg_integer(),
          optional(:modifier) => non_neg_integer()
        }

  @doc """
  Allocates a CPU-mapped DRM dumb buffer and registers a KMS framebuffer (`ADDFB2`).

  ## Options
    * `:fourcc` - pixel format string or integer code (default: `"XR24"`)
    * `:bpp` - explicit bits per pixel (`8`, `16`, `24`, or `32`; inferred from `:fourcc` when omitted)
  """
  @spec create_dumb(Device.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def create_dumb(dev, width, height, opts \\ [])

  def create_dumb(%Device{ref: dev_ref}, width, height, opts)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    fourcc_opt = Keyword.get(opts, :fourcc, "XR24")

    with {:ok, fourcc_code} <- FourCC.parse(fourcc_opt),
         fourcc_name = FourCC.decode(fourcc_code),
         {:ok, bpp} <- resolve_bpp(Keyword.get(opts, :bpp), fourcc_name),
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
         kind: :dumb,
         planes: [%{pitch: pitch, offset: 0, modifier: 0}]
       }}
    end
  end

  def create_dumb(%Device{}, _w, _h, _opts), do: {:error, :invalid_dimensions}

  @doc """
  Allocates a dumb buffer, executes `fun.(buf)`, and destroys the buffer afterward.
  """
  @spec with_dumb(Device.t(), pos_integer(), pos_integer(), keyword(), (t() -> result)) ::
          result | {:error, term()}
        when result: var
  def with_dumb(%Device{} = dev, width, height, opts \\ [], fun) when is_function(fun, 1) do
    with {:ok, buf} <- create_dumb(dev, width, height, opts) do
      try do
        fun.(buf)
      after
        destroy(buf)
      end
    end
  end

  @doc """
  Imports one or more DMA-BUF file descriptors via `PRIME_FD_TO_HANDLE` and
  registers a zero-copy KMS framebuffer (`ADDFB2`).

  Each plane entry's `:fd` may be a `%Phosphor.DmaBuf{}` struct or a raw
  non-negative integer file descriptor. Importing does not take ownership of
  the caller's file descriptors; the caller remains responsible for closing
  them after import (or letting `%Phosphor.DmaBuf{}` close on GC).

  ## Options
    * `:fourcc` - pixel format string or integer code (required)
    * `:planes` - list of 1..4 plane maps `%{fd: fd_or_dmabuf, pitch: pitch, offset: 0, modifier: 0}` (required)
    * `:modifiers` - set `DRM_MODE_FB_MODIFIERS` flag (default: `true` if any plane has non-zero `:modifier`)
  """
  @spec import_dmabuf(Device.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def import_dmabuf(%Device{ref: dev_ref}, width, height, opts)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 and is_list(opts) do
    with {:ok, fourcc_opt} <- fetch_opt(opts, :fourcc),
         {:ok, planes} <- fetch_planes(opts),
         {:ok, fourcc_code} <- FourCC.parse(fourcc_opt),
         {:ok, plane_tuples, plane_infos, total_size} <- encode_planes(planes) do
      fourcc_name = FourCC.decode(fourcc_code)

      has_modifier =
        Keyword.get_lazy(opts, :modifiers, fn ->
          Enum.any?(plane_infos, &(&1.modifier != 0))
        end)

      fb_flags = if has_modifier, do: @drm_mode_fb_modifiers, else: 0

      case NIF.buffer_import_dmabuf(dev_ref, width, height, fourcc_code, plane_tuples, fb_flags) do
        {:ok, {buf_ref, fb_id, handle}} ->
          %{pitch: first_pitch} = hd(plane_infos)

          {:ok,
           %__MODULE__{
             ref: buf_ref,
             fb_id: fb_id,
             handle: handle,
             width: width,
             height: height,
             pitch: first_pitch,
             size: total_size,
             fourcc: fourcc_name,
             kind: :dmabuf,
             planes: plane_infos
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  def import_dmabuf(%Device{}, _w, _h, _opts), do: {:error, :invalid_arguments}

  @doc """
  Exports a buffer's primary GEM handle as a GC-managed `%Phosphor.DmaBuf{}`
  (`DRM_IOCTL_PRIME_HANDLE_TO_FD`, `O_CLOEXEC | O_RDWR`).
  """
  @spec export_dmabuf(Device.t(), t()) :: {:ok, DmaBuf.t()} | {:error, term()}
  def export_dmabuf(%Device{ref: dev_ref}, %__MODULE__{ref: buf_ref}) do
    case NIF.buffer_export_dmabuf(dev_ref, buf_ref) do
      {:ok, {dmabuf_ref, fd, size}} ->
        {:ok, %DmaBuf{ref: dmabuf_ref, fd: fd, size: size}}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Exports a buffer as a `%Phosphor.DmaBuf{}`, passes it to `fun.(dmabuf)`, and
  closes it deterministically afterward.
  """
  @spec with_dmabuf(Device.t(), t(), (DmaBuf.t() -> result)) :: result | {:error, term()}
        when result: var
  def with_dmabuf(%Device{} = dev, %__MODULE__{} = buf, fun) when is_function(fun, 1) do
    with {:ok, dmabuf} <- export_dmabuf(dev, buf) do
      try do
        fun.(dmabuf)
      after
        DmaBuf.close(dmabuf)
      end
    end
  end

  @doc """
  Writes raw pixel bytes directly into a mapped dumb buffer at `offset`.
  """
  @spec write(t(), iodata(), non_neg_integer()) :: :ok | {:error, term()}
  def write(%__MODULE__{ref: buf_ref}, data, offset \\ 0)
      when is_integer(offset) and offset >= 0 do
    NIF.buffer_write(buf_ref, offset, data)
  end

  @doc """
  Copies packed pixel rows into a mapped dumb buffer while respecting the
  buffer's hardware row `pitch` (stride).

  ## Options
    * `:x` - destination X offset in pixels (default: `0`)
    * `:y` - destination Y offset in pixels (default: `0`)
    * `:width` - region width in pixels (default: `buf.width - x`)
    * `:height` - region height in pixels (default: `buf.height - y`)
    * `:stride` - source row stride in bytes (`0` defaults to tightly packed `width * bpp / 8`)
  """
  @spec write_rows(t(), iodata(), keyword()) :: :ok | {:error, term()}
  def write_rows(%__MODULE__{ref: buf_ref, width: bw, height: bh}, data, opts \\ []) do
    x = Keyword.get(opts, :x, 0)
    y = Keyword.get(opts, :y, 0)
    w = Keyword.get(opts, :width, max(0, bw - x))
    h = Keyword.get(opts, :height, max(0, bh - y))
    stride = Keyword.get(opts, :stride, 0)

    if is_integer(x) and x >= 0 and is_integer(y) and y >= 0 and
         is_integer(w) and w >= 0 and is_integer(h) and h >= 0 and
         is_integer(stride) and stride >= 0 do
      NIF.buffer_write_rows(buf_ref, data, stride, x, y, w, h)
    else
      {:error, :invalid_arguments}
    end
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
  Clears an entire mapped dumb buffer with the packed pixel value (default `0`).
  """
  @spec clear(t(), non_neg_integer()) :: :ok | {:error, term()}
  def clear(%__MODULE__{ref: buf_ref}, pixel \\ 0)
      when is_integer(pixel) and pixel >= 0 and pixel <= 0xFFFFFFFF do
    NIF.buffer_clear(buf_ref, pixel)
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
        ) :: :ok | {:error, term()}
  def fill_rect(%__MODULE__{ref: buf_ref}, x, y, w, h, pixel)
      when is_integer(x) and x >= 0 and is_integer(y) and y >= 0 and
             is_integer(w) and w >= 0 and is_integer(h) and h >= 0 and
             is_integer(pixel) and pixel >= 0 and pixel <= 0xFFFFFFFF do
    NIF.buffer_fill_rect(buf_ref, x, y, w, h, pixel)
  end

  def fill_rect(%__MODULE__{}, _x, _y, _w, _h, _pixel), do: {:error, :invalid_arguments}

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

  defp resolve_bpp(nil, fourcc_name), do: FourCC.bpp(fourcc_name)
  defp resolve_bpp(bits, _fourcc_name) when bits in [8, 16, 24, 32], do: {:ok, bits}
  defp resolve_bpp(other, _fourcc_name), do: {:error, {:invalid_bpp, other}}

  defp fetch_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {:missing_option, key}}
    end
  end

  defp fetch_planes(opts) do
    case Keyword.fetch(opts, :planes) do
      {:ok, [_ | _] = planes} when length(planes) <= 4 -> {:ok, planes}
      {:ok, _} -> {:error, :invalid_planes}
      :error -> {:error, {:missing_option, :planes}}
    end
  end

  defp encode_planes(planes) do
    Enum.reduce_while(planes, {:ok, [], [], nil}, fn plane, {:ok, tuples, infos, sz_acc} ->
      with true <- is_map(plane) or {:error, :invalid_plane},
           {:ok, fd, plane_size} <- extract_plane_fd(plane),
           {:ok, pitch} <- fetch_pos_int(plane, :pitch),
           {:ok, offset} <- fetch_non_neg_int(plane, :offset, 0),
           {:ok, modifier} <- fetch_u64(plane, :modifier, 0) do
        info = %{pitch: pitch, offset: offset, modifier: modifier}
        next_size = sz_acc || plane_size
        {:cont, {:ok, [{fd, pitch, offset, modifier} | tuples], [info | infos], next_size}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, tuples, infos, total_size} ->
        {:ok, Enum.reverse(tuples), Enum.reverse(infos), total_size}

      {:error, _} = err ->
        err
    end
  end

  defp extract_plane_fd(%{fd: %DmaBuf{size: sz} = dmabuf}) do
    case DmaBuf.fd(dmabuf) do
      {:ok, fd} -> {:ok, fd, sz}
      {:error, _} = err -> err
    end
  end

  defp extract_plane_fd(%{fd: fd}) when is_integer(fd) and fd >= 0, do: {:ok, fd, nil}
  defp extract_plane_fd(_), do: {:error, :invalid_plane_fd}

  defp fetch_pos_int(map, key) do
    case Map.get(map, key) do
      v when is_integer(v) and v > 0 and v <= 0xFFFFFFFF -> {:ok, v}
      _ -> {:error, {:invalid_plane_field, key}}
    end
  end

  defp fetch_non_neg_int(map, key, default) do
    case Map.get(map, key, default) do
      v when is_integer(v) and v >= 0 and v <= 0xFFFFFFFF -> {:ok, v}
      _ -> {:error, {:invalid_plane_field, key}}
    end
  end

  defp fetch_u64(map, key, default) do
    case Map.get(map, key, default) do
      v when is_integer(v) and v >= 0 and v <= 0xFFFFFFFFFFFFFFFF -> {:ok, v}
      _ -> {:error, {:invalid_plane_field, key}}
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(
          %Phosphor.Buffer{fb_id: fb, width: w, height: h, fourcc: fcc, kind: kind, pitch: p},
          _opts
        ) do
      concat([
        "#Phosphor.Buffer<",
        to_string(kind),
        " fb=",
        to_string(fb),
        " ",
        to_string(w),
        "x",
        to_string(h),
        " ",
        fcc,
        " pitch=",
        to_string(p),
        ">"
      ])
    end
  end
end
