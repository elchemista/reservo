defmodule Reservo.CalendarTest do
  use ExUnit.Case, async: true

  alias Reservo.{Allocation, Availability, Pricing, RatePlan, Resource, Window}

  test "a continuous seven-night tier keeps its weekly amount across calendar years" do
    resource = resource()
    {:ok, stay} = Window.from_dates(~D[2027-12-29], ~D[2028-01-05], resource.time_zone)

    {:ok, plan} =
      RatePlan.cast(resource.id, "nightly", 1, %{
        currency: "EUR",
        unit: :night,
        seasons: [
          %{from: ~D[2027-12-29], to: ~D[2028-01-01], amount: 50_000, weekly_amount: 300_000},
          %{from: ~D[2028-01-01], to: ~D[2028-01-05], amount: 50_000, weekly_amount: 300_000}
        ],
        extras: [%{id: "linen", amount: 2_000, unit: :person, required: true}]
      })

    assert {:ok, pricing} = Pricing.prepare(plan, stay, resource.time_zone)
    assert Map.keys(pricing.years) |> Enum.sort() == [2027, 2028]
    assert byte_size(pricing.years[2028]) == 366

    assert {:ok, quote} = Pricing.quote(plan, resource, stay, 2, pricing: pricing)
    assert quote.total == %{amount: 304_000, currency: "EUR"}
    assert [%{unit: :week, amount: 300_000}, %{id: "linen", amount: 4_000}] = quote.lines
    assert {:ok, ^quote} = Pricing.quote(plan, resource, stay, 2)
  end

  test "the occupancy bitmap preserves adjacent intervals and turnaround gaps" do
    resource = resource(%{turnaround_seconds: 1_800})
    coverage = window(~U[2027-07-18 00:00:00Z], ~U[2027-07-19 00:00:00Z])
    morning = window(~U[2027-07-18 08:00:00Z], ~U[2027-07-18 12:00:00Z])
    too_soon = window(~U[2027-07-18 12:00:00Z], ~U[2027-07-18 16:00:00Z])
    afternoon = window(~U[2027-07-18 12:30:00Z], ~U[2027-07-18 16:00:00Z])
    now = ~U[2027-07-17 00:00:00Z]

    allocations = [
      %Allocation{
        id: "a1",
        resource_id: resource.id,
        window: Availability.bounds(resource, morning)
      }
    ]

    assert {:ok, bitmap} = Availability.prepare(resource, allocations, coverage)

    assert {:error, :slot_taken} =
             Availability.check(resource, too_soon, allocations, 1, now, calendar: bitmap)

    assert {:ok, occupied} =
             Availability.check(resource, afternoon, allocations, 1, now, calendar: bitmap)

    assert DateTime.compare(occupied.to, ~U[2027-07-18 16:30:00Z]) == :eq
    assert {:ok, ^occupied} = Availability.check(resource, afternoon, allocations, 1, now)
  end

  test "civil nights survive a daylight-saving transition and ambiguous times require a choice" do
    zone = "Europe/Rome"
    resource = resource()

    assert {:error, :nonexistent_local_time} =
             Window.from_local(~N[2027-03-28 02:30:00], ~N[2027-03-28 04:00:00], zone)

    assert {:error, :ambiguous_local_time} =
             Window.from_local(~N[2027-10-31 02:30:00], ~N[2027-10-31 04:00:00], zone)

    assert {:ok, first} =
             Window.from_local(~N[2027-10-31 02:30:00], ~N[2027-10-31 04:00:00], zone,
               ambiguous: :earliest
             )

    assert {:ok, last} =
             Window.from_local(~N[2027-10-31 02:30:00], ~N[2027-10-31 04:00:00], zone,
               ambiguous: :latest
             )

    assert DateTime.diff(last.from, first.from) == 3_600
    {:ok, stay} = Window.from_dates(~D[2027-10-31], ~D[2027-11-01], zone)
    assert DateTime.diff(stay.to, stay.from, :hour) == 25

    {:ok, plan} =
      RatePlan.cast(resource.id, "nightly", 1, %{currency: "EUR", unit: :night, amount: 20_000})

    assert {:ok, %{total: %{amount: 20_000}}} = Pricing.quote(plan, resource, stay, 1)
  end

  defp resource(rules \\ %{}) do
    %Resource{id: "resource-1", revision: 1, capacity: 8, time_zone: "Europe/Rome", rules: rules}
  end

  defp window(from, to) do
    {:ok, window} = Window.cast(%{from: from, to: to})
    window
  end
end
