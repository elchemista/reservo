defmodule Reservo.EngineRulesTest do
  use ExUnit.Case, async: true

  alias Reservo.{Index, Resource.Input, Search.Query, Storage.Memory}
  alias Reservo.Window.Request

  @now ~U[2027-01-01 10:00:00Z]
  @saturday ~D[2027-07-10]
  @week %{from: @saturday, to: ~D[2027-07-17]}
  @charter %{
    allowed_start_days: [6],
    allowed_end_days: [6],
    check_in_time: "15:00",
    check_out_time: ~T[10:00:00],
    minimum_nights: 7,
    maximum_nights: 14,
    minimum_notice_days: 1
  }
  @skipper %{id: "skipper", amount: 100_000, required: true, unit: :week}

  setup do
    store = start_supervised!({Memory, []})
    [storage: {Memory, store}]
  end

  defp register(engine, id, rules, plan) do
    input = %Input{capacity: 8, time_zone: "Europe/Rome", rules: rules}
    assert {:ok, _} = Reservo.register_resource(engine, input, id: id)
    assert {:ok, _} = Reservo.put_rate_plan(engine, id, "rate", Map.put(plan, :currency, "EUR"))
    input
  end

  defp args(id, window) do
    %{window: window, party_size: 2, resource_id: id, rate_plan_id: "rate", now: @now}
  end

  defmodule Room do
    @behaviour Reservo.Resource
    defstruct [:beds, :zone, :arrival, :departure, :min_stay]

    @impl true
    def capacity(room), do: room.beds
    @impl true
    def time_zone(room), do: room.zone
    @impl true
    def rules(room),
      do: %{
        check_in_time: room.arrival,
        check_out_time: room.departure,
        minimum_nights: room.min_stay
      }
  end

  test "a struct can implement the behaviour directly, independently of other resource types", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage)
    room = %Room{beds: 2, zone: "Europe/Rome", arrival: "15:00", departure: "11:00", min_stay: 2}
    assert {:ok, %{result: result}} = Reservo.register_resource(engine, room, id: "room")
    assert result.capacity == 2 and result.attributes == %{}
    assert result.rules.check_in_time == ~T[15:00:00]

    assert {:error, :invalid_resource} =
             Reservo.update_resource(engine, "room", 1, %{room | arrival: "25:00"})

    assert {:ok, ^result} = Reservo.get_resource(engine, "room")

    assert {:ok, _} =
             Reservo.put_rate_plan(engine, "room", "rate", %{
               unit: :night,
               amount: 10_000,
               currency: "EUR"
             })

    register(engine, "boat", @charter, %{unit: :week, amount: 300_000})

    assert {:ok, %{quote: %{total: %{amount: 70_000}}}} =
             Reservo.estimate(engine, args("room", @week))

    assert {:ok, %{quote: %{total: %{amount: 300_000}}}} =
             Reservo.estimate(engine, args("boat", @week))

    assert {:error, :capacity_exceeded} =
             Reservo.estimate(engine, %{args("room", @week) | party_size: 3})

    assert {:error, :invalid_resource} = Reservo.register_resource(engine, {String, room})
    assert {:error, :invalid_resource} = Reservo.register_resource(engine, Map.from_struct(room))
  end

  test "obsolete global settings fail visibly instead of dropping restrictions", %{
    storage: storage
  } do
    for option <- [rules: @charter, default_unit: :week, weekly_pricing: :per_night] do
      assert_raise ArgumentError, ~r/set rules on each resource/, fn ->
        Reservo.new([{:storage, storage}, option])
      end
    end
  end

  test "different boarding times keep the date index selective even with over 128 schedules", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage, index: true)
    day = Date.add(Date.utc_today(), 8)
    dates = %{from: day, to: Date.add(day, 7)}

    for n <- 1..140 do
      start = Time.add(~T[08:00:00], n, :minute)
      dow = Date.day_of_week(Date.add(day, 1))

      register(engine, "other-#{n}", %{allowed_start_days: [dow], check_in_time: start}, %{
        amount: 100
      })
    end

    register(
      engine,
      "match",
      %{check_in_time: "12:00", allowed_start_days: [Date.day_of_week(day)]},
      %{amount: 100}
    )

    start_supervised!({Index, engine: engine})
    assert :ok = Index.reload(engine.index)
    assert candidates(engine, dates) == ["match"]

    assert {:ok, %{entries: [%{resource_id: "match"}] = expected}} =
             Reservo.search(engine, :all, %{window: dates})

    assert {:ok, %{entries: ^expected}} =
             Reservo.search(engine, :all, %{window: dates, source: :storage})
  end

  test "local dates resolve identically for search, availability, estimate and confirm", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage)
    register(engine, "boat", @charter, %{unit: :week, amount: 300_000, extras: [@skipper]})
    booking = args("boat", @week)

    assert {:ok, %{entries: [%{window: sold, total: total}]}} =
             Reservo.search(engine, :all, booking)

    assert total == %{amount: 400_000, currency: "EUR"}
    assert DateTime.compare(sold.from, ~U[2027-07-10 13:00:00Z]) == :eq
    assert DateTime.compare(sold.to, ~U[2027-07-17 08:00:00Z]) == :eq

    assert {:ok, %{status: :available, window: ^sold}} =
             Reservo.availability(engine, "boat", @week, now: @now)

    assert {:ok, %{window: ^sold, quote: %{total: ^total}}} = Reservo.estimate(engine, booking)

    wrong_in = %{sold | from: DateTime.add(sold.from, -60)}
    wrong_out = %{sold | to: DateTime.add(sold.to, 60)}

    for {window, reason} <- [
          {wrong_in, :invalid_check_in_time},
          {wrong_out, :invalid_check_out_time},
          {%{@week | from: ~D[2027-07-11]}, :invalid_start_day},
          {%{@week | to: ~D[2027-07-16]}, :invalid_end_day},
          {%{@week | to: ~D[2027-07-31]}, :invalid_duration}
        ] do
      assert {:error, ^reason} = Reservo.confirm(engine, %{booking | window: window})
    end

    assert {:error, :insufficient_notice} =
             Reservo.confirm(engine, %{booking | now: ~U[2027-07-10 07:00:00Z]})

    iso = %{"from" => "2027-07-10", "to" => "2027-07-17"}

    assert {:ok, %{result: %{window: ^sold, quote: %{total: ^total}}}} =
             Reservo.confirm(engine, %{booking | window: iso})

    assert {:error, :slot_taken} = Reservo.confirm(engine, booking)
    assert {:ok, false} = Reservo.any_available?(engine, :all, booking)
  end

  test "each weekly period starts at its own rate, and prorating is opt-in", %{storage: storage} do
    engine = Reservo.new(storage: storage)
    high = %{from: ~D[2027-07-13], to: ~D[2027-08-01], amount: 420_000}
    tariff = %{unit: :week, amount: 350_000, seasons: [high]}
    register(engine, "standard", @charter, tariff)
    register(engine, "split", @charter, Map.put(tariff, :weekly_pricing, :per_night))

    register(engine, "missing", @charter, %{
      unit: :week,
      amount: 350_000,
      seasons: [%{high | amount: nil}],
      weekly_pricing: :per_night
    })

    assert {:ok, %{quote: %{total: %{amount: 350_000}}}} =
             Reservo.estimate(engine, args("standard", @week))

    assert {:ok, %{quote: %{total: %{amount: 390_000}}}} =
             Reservo.estimate(engine, args("split", @week))

    assert {:error, :quote_required} = Reservo.confirm(engine, args("missing", @week))
    two_weeks = %{@week | to: ~D[2027-07-24]}

    assert {:ok, %{quote: %{total: %{amount: 770_000}}}} =
             Reservo.estimate(engine, args("standard", two_weeks))
  end

  test "nightly stays use local dates across DST and weekly extras use the same seven nights", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage)
    extra = %{id: "linen", amount: 500, unit: :person_week}

    register(engine, "room", %{check_in_time: "15:00", check_out_time: "10:00"}, %{
      unit: :night,
      amount: 50_000,
      weekly_amount: 300_000,
      extras: [@skipper, extra]
    })

    stay = args("room", %{from: ~D[2027-10-30], to: ~D[2027-11-06]})

    assert {:ok, %{quote: %{total: %{amount: 401_000}}, window: sold}} =
             Reservo.estimate(engine, Map.put(stay, :extras, ["linen"]))

    assert DateTime.diff(sold.to, sold.from, :hour) == 164
  end

  test "same-day rentals and seasonal overrides use arrival rules for both endpoints", %{
    storage: storage
  } do
    high = %{
      "from" => "2027-07-10",
      "to" => "2027-07-11",
      "rules" => %{
        "allowed_start_days" => [6],
        "check_in_time" => "18:00",
        "check_out_time" => "09:00",
        "minimum_nights" => 1
      }
    }

    engine = Reservo.new(storage: storage)
    rules = %{"check_in_time" => "10:00:00", "check_out_time" => "18:00", "seasons" => [high]}
    register(engine, "day", rules, %{unit: :day, amount: 100})

    assert {:ok, %{window: overnight}} =
             Reservo.estimate(engine, args("day", %{from: @saturday, to: ~D[2027-07-11]}))

    assert DateTime.diff(overnight.to, overnight.from, :hour) == 15
    next = %{from: ~D[2027-07-11], to: ~D[2027-07-11]}

    assert {:ok, %{window: sold, quote: %{total: %{amount: 100}}}} =
             Reservo.estimate(engine, args("day", next))

    assert DateTime.diff(sold.to, sold.from, :hour) == 8

    other = Reservo.new(storage: storage)
    assert other.id == engine.id
    assert {:ok, %{window: ^sold}} = Reservo.estimate(other, args("day", next))
  end

  test "hourly rentals allow an ongoing extension but keep lead time for a changed start", %{
    storage: storage
  } do
    rules = %{
      minimum_duration_seconds: 3600,
      minimum_notice_seconds: 7200,
      turnaround_seconds: 1800
    }

    engine = Reservo.new(storage: storage)
    register(engine, "car", rules, %{unit: :hour, amount: 2_000})
    original = %{from: ~U[2027-07-10 13:00:00Z], to: ~U[2027-07-10 14:01:00Z]}
    short = %{original | to: ~U[2027-07-10 13:59:59Z]}
    assert {:error, :invalid_duration} = Reservo.estimate(engine, args("car", short))

    assert {:ok, %{occupied: occupied, quote: %{total: %{amount: 4000}}}} =
             Reservo.estimate(engine, args("car", original))

    assert DateTime.diff(occupied.to, original.to) == 1800
    assert {:ok, %{result: booking}} = Reservo.confirm(engine, args("car", original))
    later = %{original | to: ~U[2027-07-10 16:00:00Z]}
    change = %{window: later, now: ~U[2027-07-10 13:30:00Z], command_id: "extension"}

    assert {:error, :insufficient_notice} =
             Reservo.reschedule(engine, booking.id, 1, %{
               change
               | window: %{later | from: change.now}
             })

    assert {:ok, %{result: updated}} = Reservo.reschedule(engine, booking.id, 1, change)
    assert updated.quote.total.amount == 6000
    iso = %{from: DateTime.to_iso8601(later.from), to: DateTime.to_iso8601(later.to)}

    assert {:ok, %{result: ^updated}} =
             Reservo.reschedule(engine, booking.id, 1, %{change | window: iso})
  end

  test "invalid resource rules, overlapping seasons and excessive search spans fail early", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage, max_search_days: 6)
    season = %{from: @saturday, to: @week.to, rules: %{minimum_nights: 3}}

    for rules <- [
          %{seasons: [season, season]},
          %{seasons: [%{season | rules: %{turnaround_seconds: 60}}]},
          %{minimum_nights: 3, maximum_nights: 2},
          %{seasons: [season], maximum_nights: 2},
          %{check_in_time: "25:31"},
          %{check_out_time: "10:00:00+02:00"},
          %{allowed_end_days: [0]},
          %{unsupported: true}
        ] do
      input = %Input{capacity: 8, time_zone: "Europe/Rome", rules: rules}
      assert {:error, :invalid_resource} = Reservo.register_resource(engine, input)
    end

    assert {:error, :window_too_long} = Reservo.search(engine, :all, %{window: @week})

    assert {:error, :invalid_window} =
             Reservo.search(engine, :all, %{window: %{@week | to: @now}})

    assert {:error, :invalid_query} =
             Reservo.search(engine, :all, %{
               window: %{from: @saturday, to: @saturday},
               filters: %{"tags" => {:contains_all, []}}
             })
  end

  test "the schedule index skips invalid groups and respects flexible dates and targeted updates",
       %{storage: storage} do
    today = Date.utc_today()
    first = Date.add(today, 7 + Integer.mod(6 - Date.day_of_week(today), 7))
    week = %{from: first, to: Date.add(first, 7)}
    friday = %{from: Date.add(first, -1), to: Date.add(first, 6)}
    engine = Reservo.new(storage: storage, index: [fields: [], horizon_days: 32])
    input = register(engine, "weekend", @charter, %{amount: 300})

    register(engine, "weekday", %{@charter | allowed_start_days: [1], allowed_end_days: [1]}, %{
      amount: 500
    })

    start_supervised!({Index, engine: engine})
    assert :ok = Index.reload(engine.index)
    assert %{schedule: true, coverage: coverage} = Index.status(engine.index)
    assert Date.diff(DateTime.to_date(coverage.to), today) == 32
    assert candidates(engine, week) == ["weekend"]
    assert candidates(engine, friday) == []

    assert {:ok, [%{entry: %{resource_id: "weekend"}, source: :index}]} =
             Reservo.alternatives(engine, :all, %{window: friday, flexibility: %{after_days: 1}})

    {:ok, resource} = Reservo.get_resource(engine, "weekend")
    change = %{input | rules: %{@charter | allowed_start_days: [5], allowed_end_days: [5]}}
    assert {:ok, _} = Reservo.update_resource(engine, "weekend", resource.revision, change)
    await_index(engine.index, 100)
    assert candidates(engine, week) == []
    assert candidates(engine, friday) == ["weekend"]
  end

  test "a shared schedule remains indexed when a member closes and reopens", %{storage: storage} do
    engine = Reservo.new(storage: storage, index: [schedule: true])
    day = Date.add(Date.utc_today(), 10)
    dates = %{from: day, to: Date.add(day, 1)}
    for id <- ["a", "b"], do: register(engine, id, %{minimum_nights: 1}, %{amount: 100})
    register(engine, "c", %{minimum_nights: 2}, %{amount: 100})
    start_supervised!({Index, engine: engine})
    assert :ok = Index.reload(engine.index)
    assert Enum.sort(candidates(engine, dates)) == ["a", "b"]

    {:ok, first} = Reservo.get_resource(engine, "a")
    assert {:ok, %{result: closed}} = Reservo.deactivate_resource(engine, "a", first.revision)
    await_index(engine.index, 100)
    assert candidates(engine, dates) == ["b"]

    assert {:error, :inactive_resource} =
             Reservo.confirm(engine, args("a", dates) |> Map.delete(:now))

    assert {:error, :stale_version} = Reservo.activate_resource(engine, "a", first.revision)
    assert {:ok, %{result: opened}} = Reservo.activate_resource(engine, "a", closed.revision)
    assert opened.rules == first.rules
    await_index(engine.index, 100)
    assert Enum.sort(candidates(engine, dates)) == ["a", "b"]
  end

  test "a date query evaluates each local schedule and rejects gaps or ambiguous wall times", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage)
    rules = %{check_in_time: "02:30", check_out_time: "10:00"}
    register(engine, "rome", rules, %{unit: :night, amount: 120})
    input = %Input{time_zone: "Etc/UTC", capacity: 4, rules: rules}
    {:ok, _} = Reservo.register_resource(engine, input, id: "utc")

    {:ok, _} =
      Reservo.put_rate_plan(engine, "utc", "rate", %{unit: :night, currency: "EUR", amount: 100})

    for {first, error} <- [
          {~D[2027-03-28], :nonexistent_local_time},
          {~D[2027-10-31], :ambiguous_local_time}
        ] do
      window = %{from: first, to: Date.add(first, 1)}
      assert {:error, ^error} = Reservo.confirm(engine, args("rome", window))

      assert {:ok, %{entries: [%{resource_id: "utc"}]}} =
               Reservo.search(engine, :all, %{window: window, now: @now})
    end
  end

  test "alternatives use the rules of the new arrival date across a season boundary", %{
    storage: storage
  } do
    day = Date.add(Date.utc_today(), 14)
    next = Date.add(day, 1)

    season = %{
      from: next,
      to: Date.add(next, 7),
      rules: %{minimum_nights: 1, check_in_time: "17:00"}
    }

    engine =
      Reservo.new(storage: storage, index: true)

    register(engine, "room", %{minimum_nights: 3, seasons: [season]}, %{amount: 400})
    start_supervised!({Index, engine: engine})
    assert :ok = Index.reload(engine.index)
    query = %{window: %{from: day, to: next}, flexibility: %{after_days: 1}}
    assert {:ok, %{entries: []}} = Reservo.search(engine, :all, query)
    assert {:ok, [%{source: :index, window: sold}]} = Reservo.alternatives(engine, :all, query)
    assert {:ok, from, _} = Reservo.Window.in_zone(sold, "Europe/Rome")
    assert from.hour == 17 and DateTime.to_date(from) == next
  end

  test "a selective schedule cannot bypass authorized pairs, offer filters or capacity", %{
    storage: storage
  } do
    engine = Reservo.new(storage: storage, index: [fields: ["tags"], schedule: true])
    first = Date.add(Date.utc_today(), 10)
    dates = %{from: first, to: Date.add(first, 1)}
    plan = %{amount: 100, attributes: %{"tags" => ["a", "b"]}}
    register(engine, "hidden", %{}, plan)
    register(engine, "visible", %{}, plan)
    register(engine, "different", %{}, %{amount: 200, attributes: %{"tags" => ["a"]}})
    for n <- 1..10, do: register(engine, "long-#{n}", %{minimum_nights: 2}, plan)
    start_supervised!({Index, engine: engine})
    assert :ok = Index.reload(engine.index)
    extra = for n <- 1..130, do: {"absent-#{n}", "rate"}
    pairs = [{"visible", "rate"}, {"different", "rate"}, {"hidden", "private"} | extra]
    query = %{window: dates, filters: %{"tags" => {:contains_all, ["a", "b"]}}}

    assert {:ok, %{source: :index, entries: [%{resource_id: "visible"}] = entries}} =
             Reservo.search(engine, pairs, query)

    assert {:ok, %{source: :storage, entries: ^entries}} =
             Reservo.search(engine, pairs, Map.put(query, :source, :storage))

    assert {:ok, false} = Reservo.any_available?(engine, pairs, Map.put(query, :party_size, 9))
  end

  defp candidates(engine, window) do
    {:ok, query} = Query.cast(engine, :all, %{window: window})
    reduce = fn projection, acc -> {:cont, [projection.bundle.resource.id | acc]} end
    assert {:ok, ids, _, _} = Index.read(engine, Request.bounds(query.window), query, [], reduce)
    ids
  end

  defp await_index(_key, 0), do: flunk("index did not refresh")

  defp await_index(key, attempts) do
    unless Index.status(key).ready? do
      Process.sleep(10)
      await_index(key, attempts - 1)
    end
  end
end
