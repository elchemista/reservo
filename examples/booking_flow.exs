# Run with mix run examples/booking_flow.exs
alias Reservo.{Resource.Input, Storage.Memory}

{:ok, store} = Memory.start_link()
engine = Reservo.new(storage: {Memory, store})

boat = %Input{
  capacity: 8,
  time_zone: "Europe/Rome",
  rules: %{
    allowed_start_days: [6],
    check_in_time: ~T[15:00:00],
    check_out_time: ~T[10:00:00],
    minimum_nights: 7
  },
  attributes: %{
    "kind" => "catamaran",
    "port" => "sorrento",
    "cabins" => 3,
    "equipment" => ["gps", "wifi"]
  }
}

{:ok, _} = Reservo.register_resource(engine, boat, id: "luna")

basic = %{currency: "EUR", unit: :week, amount: 140_000}
skipper = %{id: "skipper", amount: 30_000, unit: :week}
plus = Map.merge(basic, %{amount: 160_000, extras: [skipper]})

{:ok, _} = Reservo.put_rate_plan(engine, "luna", "basic", basic)
{:ok, _} = Reservo.put_rate_plan(engine, "luna", "plus", plus)

first = Date.utc_today() |> Date.add(14) |> Date.beginning_of_week(:saturday)
pairs = [{"luna", "basic"}, {"luna", "plus"}]

query = %{
  window: %{from: first, to: Date.add(first, 7)},
  party_size: 8,
  filters: %{
    "port" => "sorrento",
    "cabins" => {:gte, 3},
    "equipment" => {:contains_all, ["gps", "wifi"]},
    "offered_extras" => {:contains_all, ["skipper"]}
  },
  max_total: %{amount: 200_000, currency: "EUR"},
  sort: :total
}

{:ok, %{entries: [offer]}} = Reservo.search(engine, pairs, query)
%{amount: 160_000, currency: "EUR"} = offer.total

selected = Map.put(query, :extras, ["skipper"])
{:ok, %{entries: [chosen]}} = Reservo.search(engine, pairs, selected)
%{amount: 190_000, currency: "EUR"} = chosen.total

request = %{
  resource_id: chosen.resource_id,
  rate_plan_id: chosen.rate_plan_id,
  rate_plan_version: chosen.rate_plan_version,
  expected_total: chosen.total,
  window: chosen.window,
  party_size: selected.party_size,
  extras: selected.extras,
  caller_id: "marina",
  command_id: "order-204-hold",
  expires_at: DateTime.add(DateTime.utc_now(), 900, :second)
}

{:ok, %{result: hold}} = Reservo.hold(engine, request)
{:ok, %{entries: []}} = Reservo.search(engine, pairs, query)

confirm = [caller_id: "marina", command_id: "order-204-confirm"]
{:ok, %{result: booking}} = Reservo.confirm_hold(engine, hold.id, hold.version, confirm)
{:ok, %{replayed?: true}} = Reservo.confirm_hold(engine, hold.id, hold.version, confirm)
{:confirmed, 2} = {booking.status, booking.version}
competitor = request |> Map.delete(:expires_at) |> Map.put(:command_id, "competing-order")
{:error, :slot_taken} = Reservo.confirm(engine, competitor)
IO.inspect({booking.status, booking.quote.total}, label: "Confirmed once")

{:ok, page} =
  Reservo.catalog(engine, pairs, %{
    filters: %{"equipment" => {:contains_any, ["wifi", "radar"]}},
    facets: ["kind", "offered_extras"],
    limit: 16
  })

%{"kind" => %{"catamaran" => 1}} = page.facets

{:ok, %{result: amended}} =
  Reservo.reschedule(engine, booking.id, booking.version, %{party_size: 7})

{:ok, [current]} = Reservo.list_bookings(engine, amended.resource_id, amended.window)
{:ok, _} = Reservo.cancel(engine, current.id, current.version)
