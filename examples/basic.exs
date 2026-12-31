# Run from the Reservo checkout with mix run examples/basic.exs.
alias Reservo.Resource.Input
alias Reservo.Storage.Memory

{:ok, store} = Memory.start_link()
engine = Reservo.new(storage: {Memory, store}, id: :demo)
tomorrow = Date.utc_today() |> Date.add(1)
{:ok, window} = Reservo.Window.from_dates(tomorrow, Date.add(tomorrow, 1), "Europe/Rome")

for {id, type, capacity, price} <- [
      {"boat-1", "catamaran", 8, 180_000},
      {"car-1", "car", 5, 6_000}
    ] do
  {:ok, _} =
    Reservo.register_resource(
      engine,
      %Input{
        capacity: capacity,
        time_zone: "Europe/Rome",
        attributes: %{"type" => type}
      },
      id: id
    )

  {:ok, _} =
    Reservo.put_rate_plan(engine, id, "standard", %{currency: "EUR", unit: :day, amount: price})
end

selection = [{"boat-1", "standard"}, {"car-1", "standard"}]

{:ok, %{entries: [chosen]}} =
  Reservo.search(engine, selection, %{
    window: window,
    party_size: 8,
    max_total: %{amount: 200_000, currency: "EUR"}
  })

:ok = Reservo.subscribe(engine, {:resource, chosen.resource_id})

{:ok, receipt} =
  Reservo.confirm(engine, %{
    resource_id: chosen.resource_id,
    rate_plan_id: chosen.rate_plan_id,
    rate_plan_version: chosen.rate_plan_version,
    expected_total: chosen.total,
    window: window,
    party_size: 8,
    caller_id: "demo",
    command_id: "reservation-1"
  })

IO.inspect(receipt.result, label: "Confirmed reservation")

receive do
  update -> IO.inspect(update, label: "Calendar update")
after
  1_000 -> raise "missing calendar update"
end

{:ok, car} =
  Reservo.confirm(engine, %{
    resource_id: "car-1",
    rate_plan_id: "standard",
    party_size: 2,
    window: window,
    caller_id: "demo",
    command_id: "reservation-2"
  })

IO.inspect(car.result.id, label: "Car reservation")
