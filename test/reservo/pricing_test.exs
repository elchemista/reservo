defmodule Reservo.PricingTest do
  use ExUnit.Case, async: true

  alias Reservo.{Pricing, RatePlan, Resource, Window}

  @resource %Resource{id: "luna", revision: 1, capacity: 8, time_zone: "Europe/Rome"}
  @base %{currency: "EUR", amount: 100}

  test "hourly base rounds per seasonal band while extras cover the whole booking" do
    attrs = %{
      "unit" => "hour",
      "amount" => 100,
      "currency" => "EUR",
      "seasons" => [%{"from" => "2032-06-02", "to" => "2032-06-03", "amount" => 200}],
      "extras" =>
        for unit <- ~w(hour day night booking) do
          %{"id" => unit, "unit" => unit, "amount" => 10, "required" => true}
        end
    }

    {:ok, plan} = RatePlan.cast("luna", "seasonal", 1, attrs)

    {:ok, window} =
      Window.from_local(~N[2032-06-01 23:30:00], ~N[2032-06-02 01:15:00], @resource.time_zone)

    assert {:ok, price} = Pricing.quote(plan, @resource, window, 2)

    assert {:ok, ^price} =
             Pricing.quote(plan, @resource, window, 2, pricing: Pricing.prepare(plan))

    assert price.total == %{currency: "EUR", amount: 560}

    assert [
             %{kind: :base, quantity: 1, amount: 100},
             %{kind: :base, quantity: 2, amount: 400},
             %{id: "hour", quantity: 2},
             %{id: "day", quantity: 2},
             %{id: "night", quantity: 1},
             %{id: "booking", quantity: 1}
           ] = price.lines
  end

  test "a same-day booking has no billable nights, even for an unpriced extra" do
    attrs = Map.put(@base, :extras, [%{id: "overnight", unit: :night, required: true}])
    {:ok, plan} = RatePlan.cast("luna", "day", 1, attrs)

    {:ok, window} =
      Window.from_local(~N[2032-06-01 10:00:00], ~N[2032-06-01 16:00:00], @resource.time_zone)

    assert {:ok, %{total: %{amount: 100}, missing: [], lines: [_, %{amount: 0, quantity: 0}]}} =
             Pricing.quote(plan, @resource, window, 2)

    assert {:error, :invalid_duration} =
             Pricing.quote(%{plan | unit: :night}, @resource, window, 2)
  end

  test "the remaining nights after a full week use the nightly rate" do
    attrs = Map.merge(@base, %{unit: :night, weekly_amount: 500})
    {:ok, plan} = RatePlan.cast("luna", "night", 1, attrs)
    {:ok, window} = Window.from_dates(~D[2032-06-01], ~D[2032-06-10], @resource.time_zone)

    assert {:ok,
            %{
              total: %{amount: 700},
              lines: [
                %{unit: :week, quantity: 1},
                %{from: ~D[2032-06-08], unit: :night, quantity: 2}
              ]
            }} = Pricing.quote(plan, @resource, window, 2)
  end

  test "a quote rejects a different resource, invalid party size or malformed extras" do
    {:ok, plan} = RatePlan.cast("luna", "day", 1, @base)
    {:ok, window} = Window.from_dates(~D[2032-06-01], ~D[2032-06-02], @resource.time_zone)

    assert {:error, :invalid_rate_plan} =
             Pricing.quote(plan, %{@resource | id: "sole"}, window, 2)

    assert {:error, :invalid_party_size} = Pricing.quote(plan, @resource, window, 0)
    assert {:error, :invalid_extras} = Pricing.quote(plan, @resource, window, 2, extras: "fuel")
  end

  test "invalid rate plans fail as a whole, including malformed seasons and duplicate extras" do
    season = %{from: "2032-06-01", to: "2032-07-01", amount: 200}
    extra = %{id: "fuel", amount: 10}

    for invalid <- [
          %{currency: "eur"},
          %{unit: "minute"},
          %{amount: -1},
          %{seasons: season},
          %{seasons: [season, season]},
          %{seasons: [season, nil]},
          %{seasons: [%{season | to: nil}]},
          %{extras: extra},
          %{extras: [extra, extra]},
          %{extras: [extra, nil]}
        ] do
      assert {:error, :invalid_rate_plan} =
               RatePlan.cast("luna", "day", 1, Map.merge(@base, invalid))
    end
  end

  test "the bitmap limit counts distinct tiers including the base rate" do
    seasons =
      for amount <- 1..255 do
        date = Date.add(~D[2032-01-01], amount)
        %{from: date, to: Date.add(date, 1), amount: amount}
      end

    attrs = Map.put(@base, :seasons, seasons)
    assert {:ok, _} = RatePlan.cast("luna", "day", 1, attrs)

    assert {:error, :too_many_price_tiers} =
             RatePlan.cast("luna", "day", 1, %{attrs | amount: 256})
  end
end
