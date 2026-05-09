defmodule Phosphor.DriverProfile.Standard do
  @moduledoc """
  Default mainline Linux KMS driver profile.

  Configures HDR via the standard `"HDR_OUTPUT_METADATA"` connector blob property
  and optional `"Colorspace"` enum property (such as `"BT2020_RGB"` or `"BT2020_YCC"`).
  """

  @behaviour Phosphor.DriverProfile

  alias Phosphor.{Atomic, HDR}
  alias Phosphor.HDR.Metadata

  @impl true
  def matches?(_driver_info), do: true

  @impl true
  def configure_hdr(%Atomic{} = req, %{device: dev, connector_id: conn_id} = ctx, opts) do
    mode = Keyword.get(opts, :mode, :hdr10)
    colorspace = Keyword.get(opts, :colorspace, :default)

    req =
      case mode do
        :sdr ->
          cs = if colorspace == :default, do: "Default", else: colorspace

          req
          |> Atomic.set_property(conn_id, "HDR_OUTPUT_METADATA", 0)
          |> maybe_set_colorspace(conn_id, cs, ctx)

        other when other in [:hdr10, :hlg] ->
          cs = if colorspace == :default, do: "BT2020_RGB", else: colorspace

          meta =
            Keyword.get_lazy(opts, :metadata, fn ->
              if other == :hlg, do: Metadata.hlg_bt2020(), else: Metadata.hdr10_bt2020()
            end)

          case HDR.create_metadata_blob(dev, meta) do
            {:ok, blob_id} ->
              req
              |> Atomic.track_blob(blob_id)
              |> Atomic.set_property(conn_id, "HDR_OUTPUT_METADATA", blob_id)
              |> maybe_set_colorspace(conn_id, cs, ctx)

            {:error, reason} ->
              {:error, reason}
          end

        other ->
          {:error, {:unsupported_hdr_mode, other}}
      end

    case req do
      %Atomic{} = updated -> {:ok, updated}
      {:error, _} = err -> err
    end
  end

  defp maybe_set_colorspace(req, _conn_id, cs, _ctx) when cs in [nil, false], do: req

  defp maybe_set_colorspace(req, conn_id, cs, %{topology: topo}) do
    case Phosphor.Topology.get_property(topo, conn_id, "Colorspace") do
      {:ok, _prop} -> Atomic.set_property(req, conn_id, "Colorspace", cs)
      {:error, :property_not_found} -> req
    end
  end

  defp maybe_set_colorspace(req, conn_id, cs, _ctx) do
    Atomic.set_property(req, conn_id, "Colorspace", cs)
  end
end
