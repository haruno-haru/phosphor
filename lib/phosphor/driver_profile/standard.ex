defmodule Phosphor.DriverProfile.Standard do
  @moduledoc """
  Default mainline Linux KMS driver profile.

  Configures HDR via the standard `"HDR_OUTPUT_METADATA"` connector deferred blob
  property and optional `"Colorspace"` enum property (such as `"BT2020_RGB"` or
  `"BT2020_YCC"`). Pure and side-effect-free until `Phosphor.Atomic.commit/3`.
  """

  @behaviour Phosphor.DriverProfile

  alias Phosphor.{Atomic, Connector, Device, Topology}
  alias Phosphor.HDR.Metadata

  @impl true
  def matches?(_driver_info), do: true

  @impl true
  def configure_hdr(%Atomic{} = req, ctx, opts) when is_map(ctx) do
    mode = Keyword.get(opts, :mode, :hdr10)
    colorspace = Keyword.get(opts, :colorspace, :default)

    with {:ok, conn_id} <- extract_connector_id(ctx) do
      case mode do
        :sdr ->
          cs = if colorspace == :default, do: "Default", else: colorspace

          updated =
            req
            |> Atomic.set_property(conn_id, "HDR_OUTPUT_METADATA", 0)
            |> maybe_set_colorspace(conn_id, cs, ctx)

          {:ok, updated}

        other when other in [:hdr10, :hlg] ->
          cs = if colorspace == :default, do: "BT2020_RGB", else: colorspace

          meta =
            Keyword.get_lazy(opts, :metadata, fn ->
              if other == :hlg, do: Metadata.hlg_bt2020(), else: Metadata.hdr10_bt2020()
            end)

          with {:ok, bin} <- Metadata.encode(meta) do
            updated =
              req
              |> Atomic.set_property_blob(conn_id, "HDR_OUTPUT_METADATA", bin)
              |> maybe_set_colorspace(conn_id, cs, ctx)

            {:ok, updated}
          end

        other ->
          {:error, {:unsupported_hdr_mode, other}}
      end
    end
  end

  defp extract_connector_id(%{connector: %Connector{id: id}}), do: {:ok, id}
  defp extract_connector_id(%{connector_id: id}) when is_integer(id) and id > 0, do: {:ok, id}
  defp extract_connector_id(_), do: {:error, :missing_connector}

  defp maybe_set_colorspace(req, _conn_id, cs, _ctx) when cs in [nil, false], do: req

  defp maybe_set_colorspace(req, conn_id, cs, ctx) do
    prop_source =
      cond do
        match?(%Topology{}, Map.get(ctx, :topology)) ->
          Map.get(ctx, :topology)

        match?(%Device{properties: m} when map_size(m) > 0, Map.get(ctx, :device)) ->
          Map.get(ctx, :device)

        true ->
          nil
      end

    case prop_source do
      nil ->
        Atomic.set_property(req, conn_id, "Colorspace", cs)

      source ->
        case Topology.get_property(source, conn_id, "Colorspace") do
          {:ok, _prop} -> Atomic.set_property(req, conn_id, "Colorspace", cs)
          {:error, :property_not_found} -> req
        end
    end
  end
end
