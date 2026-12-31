# mix run examples/portal_filters.exs
# The portal resolves the port, guest capacity, equipment codes and service IDs.
# Amounts in a Reservo plan are integer cents for EUR.
defmodule Demo.PortalFilters do
  @behaviour Reservo.Resource

  @fields ~w(port kind cabins berths equipment offered_extras)

  def fields, do: @fields

  @impl true
  def capacity(boat), do: boat.guest_capacity
  @impl true
  def time_zone(boat), do: boat.port_time_zone
  @impl true
  def rules(boat) do
    %{
      check_in_time: boat.check_in_time,
      check_out_time: boat.check_out_time,
      allowed_start_days: boat.check_in_days,
      minimum_nights: boat.minimum_charter_days
    }
  end

  @impl true
  def attributes(boat) do
    %{
      "port" => boat.port_id,
      "kind" => boat.kind,
      "cabins" => boat.cabins,
      "berths" => boat.berths,
      "equipment" => boat.equipment
    }
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

  # Reservo derives offered_extras automatically from these entries.
  def plan(amount, extras) do
    %{
      currency: "EUR",
      unit: :week,
      amount: amount,
      extras: extras
    }
  end

  # opts has the shape returned by Yat.Search.Query.filter_options/3.
  # "skipper" means available here. The customer selects paid extras separately.
  def query(opts, port_id, selected) do
    offered = if opts[:skipper], do: ["skipper" | selected], else: selected

    filters = %{
      "port" => port_id,
      "kind" => opts[:kind],
      "cabins" => minimum(opts[:cabins]),
      "berths" => minimum(opts[:berths]),
      "equipment" => all_tags(opts[:equipment]),
      "offered_extras" => all_tags(offered)
    }

    base = %{
      party_size: max(1, opts[:people] || 1),
      filters: Map.reject(filters, fn {_, value} -> is_nil(value) end),
      limit: opts[:per_page] || 16,
      facets: ["kind", "offered_extras"]
    }

    with nil <- opts[:license], {:ok, low, high} <- budget(opts[:price]) do
      case opts[:dates] do
        %{start: %Date{} = first, end: %Date{} = last} ->
          {:ok,
           Map.merge(base, %{
             window: %{from: first, to: last},
             extras: selected,
             min_total: low,
             max_total: high,
             sort: :total
           })}

        nil when is_nil(low) and is_nil(high) and selected == [] ->
          {:catalog, base}

        _ ->
          {:error, :dates_required}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :map_license_in_portal}
    end
  end

  defp minimum(n) when is_integer(n) and n > 0, do: {:gte, n}
  defp minimum(_), do: nil
  defp all_tags([_ | _] = tags), do: {:contains_all, Enum.uniq(tags)}
  defp all_tags(_), do: nil

  # The portal treats its default range as an unset filter.
  defp budget(nil), do: {:ok, nil, nil}
  defp budget(%{min: 0, max: 5_000}), do: {:ok, nil, nil}

  defp budget(%{min: m, max: n}) when is_integer(m) and is_integer(n) and m >= 0 and m <= n,
    do: {:ok, %{currency: "EUR", amount: m * 100}, %{currency: "EUR", amount: n * 100}}

  defp budget(_), do: {:error, :unsupported_price_range}
end

alias Demo.PortalFilters, as: Portal
alias Reservo.{Index, Storage.Memory}

{:ok, store} = Memory.start_link()

engine =
  Reservo.new(
    storage: {Memory, store},
    allowed_filters: Portal.fields(),
    index: [fields: Portal.fields(), time_zone: "Europe/Rome", horizon_months: 6]
  )

boat = %{
  guest_capacity: 8,
  port_id: "sorrento",
  port_time_zone: "Europe/Rome",
  kind: "catamaran",
  cabins: 4,
  berths: 8,
  equipment: ["gps", "wifi"],
  check_in_days: [6],
  check_in_time: "16:00",
  check_out_time: "09:00",
  minimum_charter_days: 7
}

{:ok, _} = Reservo.register_resource(engine, {Portal, boat}, id: "luna")
cleaning = %{id: "cleaning", amount: 10_000, required: true, unit: :booking}
skipper = %{id: "skipper", amount: 30_000, unit: :week}
{:ok, _} = Reservo.put_rate_plan(engine, "luna", "basic", Portal.plan(130_000, [cleaning]))

{:ok, _} =
  Reservo.put_rate_plan(engine, "luna", "plus", Portal.plan(150_000, [cleaning, skipper]))

{:ok, _} = Index.start_link(engine: engine)
:ok = Index.reload(engine.index)
# The host builds these pairs from the current user's access.
pairs = [{"luna", "basic"}, {"luna", "plus"}]
today = Date.utc_today()
saturday = Date.add(today, 7 + Integer.mod(6 - Date.day_of_week(today), 7))

opts = %{
  dates: %{start: saturday, end: Date.add(saturday, 7)},
  people: 8,
  kind: "catamaran",
  cabins: 3,
  berths: 8,
  equipment: ["gps", "wifi"],
  skipper: true,
  price: %{min: 0, max: 2000},
  per_page: 16
}

for {selected, cents} <- [{[], 160_000}, {["skipper"], 190_000}] do
  {:ok, query} = Portal.query(opts, "sorrento", selected)
  {:ok, %{source: :index, entries: [offer] = entries}} = Reservo.search(engine, pairs, query)
  %{rate_plan_id: "plus", total: %{amount: ^cents}} = offer

  {:ok, %{source: :storage, entries: ^entries}} =
    Reservo.search(engine, pairs, Map.put(query, :source, :storage))

  IO.inspect({offer.resource_id, offer.rate_plan_id, selected, offer.total})
end

{:ok, query} = Portal.query(opts, "sorrento", ["skipper"])
{:ok, %{entries: []}} = Reservo.search(engine, [{"luna", "basic"}], query)
{:ok, %{entries: []}} = Reservo.search(engine, pairs, put_in(query.max_total.amount, 180_000))
{:catalog, catalog} = Portal.query(Map.drop(opts, [:dates, :price, :skipper]), "sorrento", [])

{:ok, %{source: :index, entries: [_, _], facets: %{"kind" => %{"catamaran" => 1}}}} =
  Reservo.catalog(engine, pairs, catalog)

{:ok, all} = Portal.query(%{opts | skipper: false}, "sorrento", [])
{:ok, %{entries: [%{total: %{amount: 140_000}}, _]}} = Reservo.search(engine, pairs, all)

{:ok, %{entries: [%{total: %{amount: 160_000}}]}} =
  Reservo.search(engine, pairs, put_in(all.min_total.amount, 150_000))
