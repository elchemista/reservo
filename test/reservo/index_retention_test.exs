defmodule Reservo.IndexRetentionTest do
  use ExUnit.Case, async: true

  alias Reservo.{Index, Resource.Input, Search.Query, Storage.Memory, Window}
  alias Reservo.Index.Retention
  alias Reservo.Window.Request

  setup do
    pid = start_supervised!({Memory, []})
    [storage: {Memory, pid}, today: Date.utc_today()]
  end

  test "calendar months follow civil midnights through short months and DST" do
    policy = Retention.new!(time_zone: "Europe/Rome", history_days: 0, horizon_months: 6)
    now = ~U[2027-01-30 23:30:00Z]
    coverage = Retention.coverage(policy, now)
    assert DateTime.compare(coverage.from, ~U[2027-01-30 23:00:00Z]) == :eq
    assert DateTime.compare(coverage.to, ~U[2027-07-30 22:00:00Z]) == :eq
    day = ~U[2027-03-27 23:00:00Z]
    current = Retention.coverage(policy, day)
    assert Retention.rollover_ms(policy, day, current) == 23 * 3_600_000 + 1
    assert Retention.rollover_ms(policy, DateTime.add(day, 23, :hour), current) == 0
    short = Retention.new!(history_days: 3, horizon_months: 1)
    window = Retention.coverage(short, ~U[2027-01-31 13:15:00Z])
    assert DateTime.to_date(window.from) == ~D[2027-01-28]
    assert DateTime.to_date(window.to) == ~D[2027-02-28]
    assert_raise ArgumentError, fn -> Retention.new!(horizon_days: 90, horizon_months: 3) end
    assert_raise ArgumentError, fn -> Retention.new!(history_days: -1) end
  end

  test "expired and future resources keep only revision metadata and can re-enter", %{
    storage: storage,
    today: today
  } do
    engine =
      Reservo.new(
        storage: storage,
        index: [horizon_months: 6, active_only: true, history_days: 0]
      )

    cutoff = Date.shift(today, month: 6)
    put(engine, "current", %{})
    put(engine, "expired", %{available_until: Date.to_iso8601(today)})
    put(engine, "future", %{available_from: cutoff})
    put(engine, "closed", %{})
    {:ok, closed} = Reservo.get_resource(engine, "closed")
    {:ok, _} = Reservo.deactivate_resource(engine, "closed", closed.revision)
    start_index(engine)
    assert %{resource_count: 1, omitted_count: 3, ready?: true} = Index.status(engine.index)
    dates = %{from: Date.add(today, 5), to: Date.add(today, 6)}

    assert {:ok, %{source: :index, entries: [%{resource_id: "current"}] = expected}} =
             Reservo.search(engine, :all, %{window: dates})

    assert {:ok, %{source: :storage, entries: ^expected}} =
             Reservo.search(engine, :all, %{window: dates, source: :storage})

    future = %{from: Date.add(cutoff, 1), to: Date.add(cutoff, 2)}

    assert {:ok, %{source: :storage, entries: [%{resource_id: "future"}]}} =
             Reservo.search(engine, [{"future", "base"}], %{window: future})

    {:ok, expired} = Reservo.get_resource(engine, "expired")

    assert {:ok, _} =
             Reservo.update_resource(
               engine,
               expired.id,
               expired.revision,
               input(%{available_until: cutoff})
             )

    :ok = Index.reload(engine.index)
    assert %{resource_count: 2, omitted_count: 2, ready?: true} = Index.status(engine.index)
    {:ok, active} = Reservo.get_resource(engine, "current")

    {:ok, _} =
      Reservo.update_resource(
        engine,
        "current",
        active.revision,
        input(%{available_until: today})
      )

    :ok = Index.reload(engine.index)
    assert %{resource_count: 1, omitted_count: 3, ready?: true} = Index.status(engine.index)

    assert {:ok, %{source: :index, entries: [%{resource_id: "expired"}]}} =
             Reservo.search(engine, :all, %{window: dates})
  end

  test "history keeps overlapping records and retaining inactive resources never reopens sales",
       %{storage: storage, today: today} do
    engine = Reservo.new(storage: storage, index: [history_days: 3, active_only: false])
    put(engine, "past", %{available_until: Date.add(today, -1)})
    put(engine, "older", %{available_until: Date.add(today, -3)})
    put(engine, "inactive", %{})
    {:ok, resource} = Reservo.get_resource(engine, "inactive")
    {:ok, _} = Reservo.deactivate_resource(engine, "inactive", resource.revision)
    start_index(engine)
    assert %{resource_count: 2, omitted_count: 1, active_only: false} = Index.status(engine.index)
    dates = %{from: Date.add(today, -2), to: Date.add(today, -1)}
    now = DateTime.new!(Date.add(today, -3), ~T[00:00:00], "Etc/UTC")

    assert {:ok, %{source: :index, entries: [%{resource_id: "past"}]}} =
             Reservo.search(engine, :all, %{window: dates, now: now})

    assert {:ok, %{source: :index, entries: []}} =
             Reservo.search(engine, :all, %{
               window: %{from: today, to: Date.add(today, 1)},
               now: now
             })
  end

  test "retention clips occupancy, rules and prices without deleting history", %{
    storage: storage,
    today: today
  } do
    engine =
      Reservo.new(
        storage: storage,
        index: [history_days: 0, horizon_days: 10, cache_prices: false]
      )

    bands =
      for offset <- [-5, 2, 20],
          do: %{from: Date.add(today, offset), to: Date.add(today, offset + 2)}

    rules = %{seasons: Enum.map(bands, &Map.put(&1, :rules, %{check_in_time: "09:00"}))}
    prices = Enum.map(bands, &Map.put(&1, :amount, 500))
    put(engine, "boat", rules, prices)
    midnight = DateTime.new!(today, ~T[00:00:00], "Etc/UTC")

    for {first, last} <- [{-120, -96}, {-3, 5}, {238, 250}, {480, 490}] do
      {:ok, _} =
        Reservo.block(engine, "boat", %{
          from: DateTime.add(midnight, first, :hour),
          to: DateTime.add(midnight, last, :hour)
        })
    end

    start_index(engine)
    assert %{cache_prices: false, coverage: coverage} = Index.status(engine.index)
    dates = %{from: Date.add(today, 2), to: Date.add(today, 3)}
    [projection] = projected(engine, dates)
    assert length(projection.bundle.resource.rules.seasons) == 1
    [plan] = projection.bundle.rate_plans
    assert length(plan.seasons) == 1
    assert projection.pricing == %{}
    assert projection.bundle.allocations == []
    assert [left, right] = projection.calendar.intervals
    assert left.from == coverage.from and right.to == coverage.to

    assert {:ok, %{source: :index, entries: [%{total: %{amount: 500}}]}} =
             Reservo.search(engine, :all, %{window: dates})

    {:ok, stored} = Reservo.get_resource(engine, "boat")
    assert length(stored.rules.seasons) == 3
    before = Date.add(today, -5)
    {:ok, past} = Window.from_dates(before, Date.add(before, 1), "Etc/UTC")

    assert {:ok, %{entries: [], source: :storage}} =
             Reservo.search(engine, :all, %{window: past, now: DateTime.add(midnight, -10, :day)})

    morning = %{from: today, to: today, check_in_time: "02:00", check_out_time: "04:00"}

    assert {:ok, %{entries: [], source: :index}} =
             Reservo.search(engine, :all, %{window: morning, now: midnight})
  end

  test "a per-resource booking limit is enforced even beyond ETS coverage", %{
    storage: storage,
    today: today
  } do
    engine = Reservo.new(storage: storage, index: [horizon_days: 7])
    rules = %{maximum_advance_months: 6, available_from: today}
    put(engine, "limited", rules)
    put(engine, "other", %{})
    start_index(engine)
    cutoff = Date.shift(today, month: 6)
    last = %{from: Date.add(cutoff, -1), to: cutoff}
    later = %{from: cutoff, to: Date.add(cutoff, 1)}
    args = %{resource_id: "limited", rate_plan_id: "base", party_size: 1, window: later}

    assert {:ok, %{entries: [%{resource_id: "other"}], source: :storage}} =
             Reservo.search(engine, :all, %{window: later})

    assert {:error, :too_far_in_advance} = Reservo.estimate(engine, args)
    assert {:error, :too_far_in_advance} = Reservo.confirm(engine, args)
    assert {:ok, _} = Reservo.confirm(engine, %{args | window: last})
  end

  test "clock postings handle seasonal hours, partial requests and flexible resources", %{
    storage: storage,
    today: today
  } do
    engine = Reservo.new(storage: storage, index: true)
    day = Date.add(today, 10)
    dates = %{from: day, to: Date.add(day, 1)}
    next = %{from: dates.to, to: Date.add(dates.to, 1)}
    season = Map.put(dates, :rules, %{check_in_time: "16:00"})
    put(engine, "a", %{check_in_time: "09:00", check_out_time: "11:00", seasons: [season]})
    put(engine, "b", %{check_in_time: "09:00", check_out_time: "10:00"})
    put(engine, "flex", %{})
    start_index(engine)
    generation = Index.status(engine.index).generation

    for {window, expected} <- [
          {Map.put(dates, :check_in_time, "09:00"), ["b", "flex"]},
          {Map.put(dates, :check_in_time, "16:00"), ["a", "flex"]},
          {Map.put(next, :check_in_time, "09:00"), ["a", "b", "flex"]},
          {Map.put(next, :check_out_time, "11:00"), ["a", "flex"]},
          {Map.merge(dates, %{check_in_time: "16:00", check_out_time: "10:00"}), ["flex"]}
        ] do
      assert projected(engine, window) |> Enum.map(& &1.bundle.resource.id) |> Enum.sort() ==
               expected

      assert {:ok, %{source: :index, entries: entries}} =
               Reservo.search(engine, :all, %{window: window})

      assert Enum.map(entries, & &1.resource_id) == expected

      assert {:ok, %{source: :storage, entries: ^entries}} =
               Reservo.search(engine, :all, %{window: window, source: :storage})
    end

    assert %{generation: ^generation, resource_count: 3} = Index.status(engine.index)
  end

  defp start_index(engine) do
    start_supervised!({Index, engine: engine})
    :ok = Index.reload(engine.index)
  end

  defp input(rules), do: %Input{time_zone: "Etc/UTC", capacity: 4, rules: rules}

  defp put(engine, id, rules, seasons \\ []) do
    {:ok, _} = Reservo.register_resource(engine, input(rules), id: id)

    {:ok, _} =
      Reservo.put_rate_plan(engine, id, "base", %{amount: 100, currency: "EUR", seasons: seasons})
  end

  defp projected(engine, window) do
    {:ok, query} = Query.cast(engine, :all, %{window: window})
    bounds = Request.bounds(query.window)

    {:ok, items, _, _} =
      Index.read(engine, bounds, query, [], fn projection, acc -> {:cont, [projection | acc]} end)

    items
  end
end
