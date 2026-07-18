defmodule Phosphor.NIF do
  @moduledoc false

  @on_load :load_nif

  @doc false
  def load_nif do
    path = Application.app_dir(:phosphor, "priv/phosphor_nif")

    case :erlang.load_nif(String.to_charlist(path), 0) do
      :ok ->
        :persistent_term.put({__MODULE__, :loaded}, true)
        :persistent_term.put({__MODULE__, :load_error}, nil)
        :ok

      {:error, reason} ->
        :persistent_term.put({__MODULE__, :loaded}, false)
        :persistent_term.put({__MODULE__, :load_error}, reason)
        :ok
    end
  end

  @doc false
  @spec loaded?() :: boolean()
  def loaded?, do: :persistent_term.get({__MODULE__, :loaded}, false)

  @doc false
  @spec load_error() :: term() | nil
  def load_error, do: :persistent_term.get({__MODULE__, :load_error}, nil)

  def device_open(_path, _universal_planes, _atomic), do: :erlang.nif_error(:nif_not_loaded)
  def device_close(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_set_master(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_drop_master(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_cap(_dev, _cap), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_resources(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_connector(_dev, _conn_id, _probe), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_encoder(_dev, _enc_id), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_crtc(_dev, _crtc_id), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_plane_resources(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_plane(_dev, _plane_id), do: :erlang.nif_error(:nif_not_loaded)

  def device_get_object_properties(_dev, _obj_id, _obj_type),
    do: :erlang.nif_error(:nif_not_loaded)

  def device_get_property(_dev, _prop_id), do: :erlang.nif_error(:nif_not_loaded)
  def device_get_blob(_dev, _blob_id), do: :erlang.nif_error(:nif_not_loaded)
  def device_create_blob(_dev, _binary), do: :erlang.nif_error(:nif_not_loaded)
  def device_destroy_blob(_dev, _blob_id), do: :erlang.nif_error(:nif_not_loaded)

  def device_atomic_commit(_dev, _grouped_ops, _flags, _user_data),
    do: :erlang.nif_error(:nif_not_loaded)

  def device_wait_vblank(_dev, _type_flags, _sequence), do: :erlang.nif_error(:nif_not_loaded)
  def device_select_events(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_cancel_select(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def device_read_events(_dev), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_create_dumb(_dev, _w, _h, _fourcc, _bpp), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_destroy(_buf), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_write(_buf, _offset, _iodata), do: :erlang.nif_error(:nif_not_loaded)

  def buffer_write_rows(_buf, _iodata, _src_stride, _x, _y, _w, _h),
    do: :erlang.nif_error(:nif_not_loaded)

  def buffer_read(_buf, _offset, _len), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_fill_rect(_buf, _x, _y, _w, _h, _pixel), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_clear(_buf, _pixel), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_fill_smpte(_buf), do: :erlang.nif_error(:nif_not_loaded)
  def buffer_export_dmabuf(_dev, _buf), do: :erlang.nif_error(:nif_not_loaded)

  def buffer_import_dmabuf(_dev, _w, _h, _fourcc, _planes, _flags),
    do: :erlang.nif_error(:nif_not_loaded)

  def dmabuf_close(_dmabuf), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_fd(_dmabuf), do: :erlang.nif_error(:nif_not_loaded)
end
