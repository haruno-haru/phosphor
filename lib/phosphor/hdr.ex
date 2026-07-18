defmodule Phosphor.HDR do
  @moduledoc """
  Standard Linux KMS HDR10 / HLG helpers.

  Uses `Phosphor.HDR.Metadata` together with `Phosphor.DriverProfile` (automatically
  selecting a matching registered profile via `Phosphor.DriverProfile.select/2` or
  falling back to `Phosphor.DriverProfile.Standard`).
  """

  alias Phosphor.{Atomic, Connector, CRTC, Device, DriverProfile, EDID, Plane}
  alias Phosphor.DriverProfile.Standard
  alias Phosphor.HDR.Metadata

  @doc """
  Returns `true` if the connector's parsed EDID advertises HDR10 (SMPTE ST 2084).
  """
  @spec hdr10_capable?(Connector.t()) :: boolean()
  def hdr10_capable?(%Connector{edid: %EDID{} = edid}), do: EDID.hdr10?(edid)
  def hdr10_capable?(_), do: false

  @doc """
  Returns `true` if the connector's parsed EDID advertises HLG.
  """
  @spec hlg_capable?(Connector.t()) :: boolean()
  def hlg_capable?(%Connector{edid: %EDID{} = edid}), do: EDID.hlg?(edid)
  def hlg_capable?(_), do: false

  @doc """
  Creates a kernel blob for `%Phosphor.HDR.Metadata{}` via `Phosphor.Device.create_blob/2`.
  """
  @spec create_metadata_blob(Device.t(), Metadata.t()) :: {:ok, pos_integer()} | {:error, term()}
  def create_metadata_blob(%Device{} = dev, %Metadata{} = meta) do
    with {:ok, bin} <- Metadata.encode(meta) do
      Device.create_blob(dev, bin)
    end
  end

  @doc """
  Applies HDR configuration to an atomic request.

  Accepts a `context` map (e.g. `%{device: dev, connector: conn, plane: plane}` or
  `%{connector_id: conn.id}`), a `%Phosphor.Connector{}`, or a connector ID.

  ## Options
    * `:mode` - `:hdr10` (default), `:hlg`, or `:sdr`
    * `:metadata` - custom `%Phosphor.HDR.Metadata{}` (defaults to BT.2020 preset)
    * `:colorspace` - colorspace enum name, `:default`, or `false`/`nil` to skip
    * `:profile` - explicit `Phosphor.DriverProfile` module (overrides automatic selection)
    * `:profiles` - candidate profile modules passed to `Phosphor.DriverProfile.select/2`
  """
  @spec configure(Atomic.t(), map() | Connector.t() | pos_integer(), keyword()) ::
          {:ok, Atomic.t()} | {:error, term()}
  def configure(%Atomic{} = req, target, opts \\ []) do
    ctx = normalize_context(target)

    profile =
      case Keyword.get(opts, :profile) do
        mod when is_atom(mod) and not is_nil(mod) ->
          mod

        nil ->
          case Map.get(ctx, :device) do
            %Device{} = dev -> DriverProfile.select(dev, Keyword.get(opts, :profiles))
            _ -> Standard
          end
      end

    profile.configure_hdr(req, ctx, opts)
  end

  defp normalize_context(%Connector{id: id} = conn), do: %{connector: conn, connector_id: id}
  defp normalize_context(id) when is_integer(id) and id > 0, do: %{connector_id: id}

  defp normalize_context(ctx) when is_map(ctx) do
    ctx
    |> maybe_put_id(:connector, :connector_id)
    |> maybe_put_id(:crtc, :crtc_id)
    |> maybe_put_id(:plane, :plane_id)
  end

  defp maybe_put_id(ctx, struct_key, id_key) do
    case {Map.get(ctx, id_key), Map.get(ctx, struct_key)} do
      {nil, %Connector{id: id}} -> Map.put(ctx, id_key, id)
      {nil, %CRTC{id: id}} -> Map.put(ctx, id_key, id)
      {nil, %Plane{id: id}} -> Map.put(ctx, id_key, id)
      _ -> ctx
    end
  end
end
