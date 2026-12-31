# mix run examples/engine_rules.exs
# One inventory, two boats with different hours, a room and an hourly car.
defmodule Demo.BoatResource do
  @behaviour Reservo.Resource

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
      allowed_end_days: boat.check_out_days,
      minimum_nights: boat.minimum_charter_days,
      maximum_nights: boat.maximum_charter_days,
      minimum_notice_days: boat.minimum_notice_days,
      seasons: boat.seasons
    }
  end

  @impl true
  def attributes(boat) do
    %{"kind" => "boat", "cabins" => boat.cabins, "equipment" => boat.equipment}
  end
end

defmodule Demo.Room do
  @behaviour Reservo.Resource
  defstruct [:beds, :zone, :arrival, :departure, :min_stay]

  @impl true
  def capacity(room), do: room.beds

  @impl true
  def time_zone(room), do: room.zone

  @impl true
  def rules(room) do
    %{check_in_time: room.arrival, check_out_time: room.departure, minimum_nights: room.min_stay}
  end

  @impl true
  def attributes(room), do: %{"kind" => "room", "beds" => room.beds}
end

alias Reservo.{Index, Resource.Input, Storage.Memory, Window}

{:ok, store} = Memory.start_link()

engine =
  Reservo.new(
    storage: {Memory, store},
    index: [
      history_days: 0,
      horizon_months: 6,
      time_zone: "Europe/Rome",
      fields: ["kind", "cabins"]
    ]
  )

today = Date.utc_today()
saturday = Date.add(today, 7 + Integer.mod(6 - Date.day_of_week(today), 7))
week = %{from: saturday, to: Date.add(saturday, 7)}

stella = %{
  guest_capacity: 8,
  port_time_zone: "Europe/Rome",
  check_in_time: "16:30",
  check_out_time: "09:00",
  check_in_days: [6],
  check_out_days: [6],
  minimum_charter_days: 7,
  maximum_charter_days: 90,
  minimum_notice_days: 1,
  cabins: 4,
  equipment: ["gps", "wifi"],
  seasons: []
}

luna = %{
  guest_capacity: 6,
  port_time_zone: "Europe/Rome",
  check_in_time: "14:00",
  check_out_time: "10:30",
  check_in_days: [5, 6],
  check_out_days: [6, 7],
  minimum_charter_days: 2,
  maximum_charter_days: 21,
  minimum_notice_days: 2,
  cabins: 3,
  equipment: ["gps"],
  seasons: [%{from: saturday, to: Date.add(saturday, 14), rules: %{minimum_nights: 5}}]
}

room =
  struct!(Demo.Room,
    beds: 2,
    zone: "Europe/Rome",
    arrival: "15:00",
    departure: "11:00",
    min_stay: 1
  )

car = %Input{
  capacity: 5,
  time_zone: "Europe/Rome",
  attributes: %{"kind" => "car"},
  rules: %{minimum_duration_seconds: 3600, turnaround_seconds: 1800}
}

for {id, resource, unit, amount} <- [
      {"stella", {Demo.BoatResource, stella}, :week, 300_000},
      {"luna", {Demo.BoatResource, luna}, :night, 40_000},
      {"room", room, :night, 12_000},
      {"car", car, :hour, 2_500}
    ] do
  {:ok, _} = Reservo.register_resource(engine, resource, id: id)

  {:ok, _} =
    Reservo.put_rate_plan(engine, id, "standard", %{unit: unit, amount: amount, currency: "EUR"})
end

{:ok, _} = Index.start_link(engine: engine)
:ok = Index.reload(engine.index)
pairs = [{"stella", "standard"}, {"luna", "standard"}]
query = %{window: week, party_size: 4, filters: %{"kind" => "boat"}}
{:ok, %{source: :index, entries: [first, second]}} = Reservo.search(engine, pairs, query)

for entry <- [first, second] do
  {:ok, arrival, departure} = Window.in_zone(entry.window, "Europe/Rome")

  IO.inspect(
    {entry.resource_id, DateTime.to_time(arrival), DateTime.to_time(departure), entry.total}
  )
end

# Restrict only this search to a local check-in time.
arrival = %{query | window: Map.put(week, :check_in_time, "14:00")}

{:ok, %{source: :index, entries: [%{resource_id: "luna"}]}} =
  Reservo.search(engine, pairs, arrival)

%{resource_count: 4, omitted_count: 0} = Index.status(engine.index)

# Reusing the other boat's exact hours must fail.
{:error, :invalid_check_in_time} =
  Reservo.confirm(engine, %{
    resource_id: second.resource_id,
    rate_plan_id: "standard",
    party_size: 4,
    window: first.window
  })

for entry <- [first, second] do
  {:ok, _} =
    Reservo.confirm(engine, %{
      resource_id: entry.resource_id,
      rate_plan_id: entry.rate_plan_id,
      rate_plan_version: entry.rate_plan_version,
      expected_total: entry.total,
      window: entry.window,
      party_size: 4,
      command_id: "book-" <> entry.resource_id
    })
end

pickup = DateTime.new!(saturday, ~T[10:00:00], "Etc/UTC")
rental = %{from: pickup, to: DateTime.add(pickup, 90, :minute)}
weekend = %{from: saturday, to: Date.add(saturday, 2)}

for {id, window, expected} <- [{"room", weekend, 24_000}, {"car", rental, 5_000}] do
  {:ok, %{quote: %{total: %{amount: ^expected}}}} =
    Reservo.estimate(engine, %{
      resource_id: id,
      rate_plan_id: "standard",
      party_size: 2,
      window: window
    })
end
