defmodule Reservo.PostgresProjectionTest do
  use ExUnit.Case, async: false

  alias Reservo.{Index, Window}
  alias Reservo.Resource.Input
  alias Reservo.Storage.{Page, Selector}
  alias Reservo.Window.Request

  @database_url System.get_env("RESERVO_TEST_DATABASE_URL")
  if is_nil(@database_url),
    do: @moduletag(skip: "set RESERVO_TEST_DATABASE_URL to run PostgreSQL integration tests")

  defmodule Repo do
    use Ecto.Repo, otp_app: :reservo, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration
    alias Reservo.Storage.Postgres.Migrations.V1

    def up do
      V1.up()
    end

    def down do
      V1.down()
    end
  end

  setup_all do
    schema =
      "reservo_projection_test_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    {:ok, supervisor} = Repo.start_link(url: @database_url, log: false, pool_size: 4)
    Process.unlink(supervisor)

    on_exit(fn ->
      Repo.query!("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      Supervisor.stop(supervisor)
    end)

    Repo.query!("CREATE SCHEMA #{schema}")
    :ok = Ecto.Migrator.up(Repo, 1, Migration, prefix: schema, log: false)
    engine = Reservo.new(repo: Repo, prefix: schema, id: schema, index: true)
    [engine: engine]
  end

  defmodule BoatResource do
    @behaviour Reservo.Resource

    @impl true
    def capacity(boat), do: boat.max_people_on_board
    @impl true
    def time_zone(boat), do: boat.port_time_zone
    @impl true
    def rules(boat) do
      %{
        allowed_start_days: boat.check_in_days,
        check_in_time: boat.check_in_time,
        check_out_time: boat.check_out_time,
        minimum_nights: boat.minimum_charter_days
      }
    end

    @impl true
    def attributes(boat), do: %{"port" => boat.port}
  end

  test "each boat keeps its own hours through storage, index refresh and confirmation", %{
    engine: engine
  } do
    day = Date.add(Date.utc_today(), 14)
    dates = %{from: day, to: Date.add(day, 7)}

    first = %{
      max_people_on_board: 6,
      port_time_zone: "Europe/Rome",
      port: "Sorrento",
      check_in_days: [Date.day_of_week(day)],
      check_in_time: "09:00",
      check_out_time: "18:00",
      minimum_charter_days: 1,
      private_note: "do not persist"
    }

    second = %{first | check_in_time: "16:30", check_out_time: "08:00", minimum_charter_days: 7}

    for {id, boat, unit} <- [{"stella", first, :day}, {"luna", second, :week}] do
      assert {:ok, _} = Reservo.register_resource(engine, {BoatResource, boat}, id: id)

      assert {:ok, _} =
               Reservo.put_rate_plan(engine, id, "base", %{
                 unit: unit,
                 amount: 100,
                 currency: "EUR"
               })
    end

    start_supervised!({Index, engine: engine})
    :ok = Index.reload(engine.index)
    pairs = [{"stella", "base"}, {"luna", "base"}]
    query = %{window: dates, filters: %{"port" => "Sorrento"}}

    assert [luna, stella] = same_entries(engine, pairs, query)
    assert local_times(luna) == {~T[16:30:00], ~T[08:00:00]}
    assert local_times(stella) == {~T[09:00:00], ~T[18:00:00]}
    assert {luna.total.amount, stella.total.amount} == {100, 800}
    assert [^stella] = same_entries(engine, pairs, %{query | window: stella.window})

    assert [^luna] =
             same_entries(engine, pairs, %{
               query
               | window: Map.put(dates, :check_in_time, "16:30")
             })

    assert [^stella] =
             same_entries(engine, pairs, %{
               query
               | window: Map.put(dates, :check_out_time, "18:00")
             })

    assert [] =
             same_entries(engine, pairs, %{
               query
               | window: Map.merge(dates, %{check_in_time: "16:30", check_out_time: "18:00"})
             })

    assert_scanned(engine, pairs, stella.window, ["stella"])
    assert_scanned(engine, pairs, Map.put(dates, :check_in_time, "16:30"), ["luna"])
    assert {:ok, stored} = Reservo.get_resource(engine, "stella")
    assert stored.attributes == %{"port" => "Sorrento"}
    refute Map.has_key?(stored, :private_note)

    generation = Index.status(engine.index).generation
    updated = %{second | check_in_time: "17:45", check_out_time: "10:00"}

    assert {:ok, _} =
             Reservo.update_resource(engine, "luna", luna.revision, {BoatResource, updated})

    await_generation(engine.index, generation, System.monotonic_time(:millisecond) + 2_000)
    assert [changed, ^stella] = same_entries(engine, pairs, query)
    assert local_times(changed) == {~T[17:45:00], ~T[10:00:00]}
    assert {:ok, ^stored} = Reservo.get_resource(engine, "stella")

    attrs = %{resource_id: "luna", rate_plan_id: "base", party_size: 2, window: luna.window}
    assert {:error, :invalid_check_in_time} = Reservo.confirm(engine, attrs)
    assert {:ok, %{result: booking}} = Reservo.confirm(engine, %{attrs | window: dates})
    assert booking.window == changed.window
    :ok = Index.reload(engine.index)
    assert [^stella] = same_entries(engine, pairs, query)
  end

  defp assert_scanned(engine, pairs, window, expected) do
    {adapter, store} = engine.storage
    {:ok, hours} = Request.cast(window)
    selector = %Selector{selection: pairs, hours: hours}

    {:ok, batch} =
      adapter.snapshot(store, fn reader ->
        adapter.scan(reader, selector, %Page{})
      end)

    assert Enum.map(batch.entries, &elem(&1, 0)) == expected
  end

  defp same_entries(engine, pairs, query) do
    assert {:ok, %{source: :storage, entries: entries}} =
             Reservo.search(engine, pairs, Map.put(query, :source, :storage))

    assert {:ok, %{source: :index, entries: ^entries}} = Reservo.search(engine, pairs, query)
    entries
  end

  defp local_times(entry) do
    {:ok, first, last} = Window.in_zone(entry.window, "Europe/Rome")

    {Time.truncate(DateTime.to_time(first), :second),
     Time.truncate(DateTime.to_time(last), :second)}
  end

  test "a silent validity change restores a future resource and a local update evicts it", %{
    engine: engine
  } do
    id = "summer-rental"
    pairs = [{id, "daily"}]
    today = Date.utc_today()
    later = Date.shift(today, month: 8)
    rules = %{available_from: later, check_in_time: "09:00", check_out_time: "18:00"}
    input = %Input{capacity: 6, time_zone: "Etc/UTC", rules: rules}
    assert {:ok, _} = Reservo.register_resource(engine, input, id: id)
    assert {:ok, _} = Reservo.put_rate_plan(engine, id, "daily", %{currency: "EUR", amount: 800})

    start_supervised!({Index, engine: engine, interval: 100, history_days: 0, horizon_months: 6})
    :ok = Index.reload(engine.index)
    initial = Index.status(engine.index)
    assert initial.omitted_count >= 1
    day = Date.add(today, 7)
    query = %{window: %{from: day, to: day, check_in_time: "09:00"}}
    assert [] = same_entries(engine, pairs, query)

    assert {:ok, %{source: :storage, entries: [%{resource_id: ^id}]}} =
             Reservo.search(engine, pairs, %{window: %{from: later, to: later}})

    writer = %{engine | id: {engine.id, :remote}, index: nil, dispatch: :deferred}
    {:ok, original} = Reservo.get_resource(writer, id)
    open = %{input | rules: %{rules | available_from: today}}
    assert {:ok, _} = Reservo.update_resource(writer, id, original.revision, open)

    await_generation(
      engine.index,
      initial.generation,
      System.monotonic_time(:millisecond) + 2_000
    )

    assert [%{resource_id: ^id, revision: revision}] = same_entries(engine, pairs, query)
    restored = Index.status(engine.index)
    assert restored.omitted_count == initial.omitted_count - 1
    assert restored.resource_count == initial.resource_count + 1

    closed = %{input | rules: %{available_until: today}}
    assert {:ok, _} = Reservo.update_resource(engine, id, revision, closed)

    await_generation(
      engine.index,
      restored.generation,
      System.monotonic_time(:millisecond) + 2_000
    )

    assert [] = same_entries(engine, pairs, query)
    assert Index.status(engine.index).omitted_count == initial.omitted_count
    assert {:ok, %{rules: %{available_until: ^today}}} = Reservo.get_resource(engine, id)
  end

  test "periodic reconciliation changes indexed filter membership after a silent commit", %{
    engine: engine
  } do
    id = "boat-1"
    input = %Input{capacity: 8, time_zone: "Etc/UTC", attributes: %{"type" => "sailboat"}}
    assert {:ok, _} = Reservo.register_resource(engine, input, id: id)

    assert {:ok, _} =
             Reservo.put_rate_plan(engine, id, "standard", %{currency: "EUR", amount: 18_000})

    start_supervised!({Index, engine: engine, interval: 75, fields: ["type"]})
    assert :ok = Index.reload(engine.index)
    %{generation: generation} = Index.status(engine.index)

    tomorrow = Date.add(Date.utc_today(), 1)
    {:ok, window} = Window.from_dates(tomorrow, Date.add(tomorrow, 1), "Etc/UTC")
    original = %{window: window, filters: %{"type" => "sailboat"}}
    updated = %{original | filters: %{"type" => "motorboat"}}

    assert {:ok, %{source: :index, entries: [%{resource_id: ^id}]}} =
             Reservo.search(engine, :all, original)

    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, updated)

    {:ok, resource} = Reservo.get_resource(engine, id)
    writer = %{engine | id: {engine.id, :independent_writer}, index: nil, dispatch: :deferred}
    :ok = Reservo.subscribe(engine, {:resource, id})

    assert {:ok, _} =
             Reservo.update_resource(writer, id, resource.revision, %{
               input
               | attributes: %{"type" => "motorboat"}
             })

    assert {:ok, %{source: :storage, entries: [%{resource_id: ^id}] = expected}} =
             Reservo.search(writer, :all, updated)

    await_generation(engine.index, generation, System.monotonic_time(:millisecond) + 2_000)

    assert {:ok, %{source: :index, entries: ^expected}} = Reservo.search(engine, :all, updated)
    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, original)
    refute_receive {:reservo, _, {:resource, ^id}, _}, 0
  end

  test "local schedules, seasonal pricing and tag filters agree before and after a booking", %{
    engine: base
  } do
    date = Date.add(Date.utc_today(), 14)
    last = Date.add(date, 7)

    high = %{
      from: date,
      to: last,
      rules: %{minimum_nights: 7, allowed_start_days: [Date.day_of_week(date)]}
    }

    opts = [
      storage: base.storage,
      allowed_filters: ["equipment", "cabins", "brand"],
      index: [fields: ["equipment", "cabins"], schedule: true]
    ]

    engine = Reservo.new(opts)
    id = "custom-charter"

    input = %Input{
      time_zone: "Europe/Rome",
      capacity: 6,
      rules: %{check_in_time: "18:00", check_out_time: "09:00", seasons: [high]},
      attributes: %{
        "equipment" => ["gps", "wifi", "oven"],
        "cabins" => 3,
        "brand" => "fleet"
      }
    }

    assert {:ok, _} = Reservo.register_resource(engine, input, id: id)

    rate = %{
      currency: "EUR",
      unit: :week,
      amount: 120_000,
      seasons: [%{from: date, to: Date.add(date, 2), amount: 150_000}]
    }

    assert {:ok, _} = Reservo.put_rate_plan(engine, id, "crew", rate)

    assert {:ok, _} =
             Reservo.put_rate_plan(
               engine,
               id,
               "bare",
               Map.put(rate, :attributes, %{"equipment" => ["gps"]})
             )

    start_supervised!({Index, engine: engine})
    assert :ok = Index.reload(engine.index)
    assert %{schedule: true, fields: fields} = Index.status(engine.index)
    assert fields == MapSet.new(["equipment", "cabins"])

    filters = %{
      "equipment" => {:contains_all, ["gps", "wifi", "gps"]},
      "cabins" => {:gte, 2.5},
      "brand" => "fleet"
    }

    query = %{window: %{from: date, to: last}, filters: filters}

    assert {:ok, %{source: :storage, entries: [entry]}} =
             Reservo.search(engine, :all, Map.put(query, :source, :storage))

    assert {:ok, %{source: :index, entries: [^entry]}} =
             Reservo.search(Reservo.new(opts), :all, query)

    assert entry.rate_plan_id == "crew"
    assert entry.total.amount == 150_000
    assert {:ok, from, to} = Window.in_zone(entry.window, "Europe/Rome")
    assert {from.hour, to.hour} == {18, 9}

    for filter <- [
          %{"equipment" => {:contains_all, ["missing"]}},
          %{"brand" => "other"},
          %{"cabins" => {:lte, 2}}
        ] do
      for source <- [:auto, :storage] do
        params = Map.merge(query, %{filters: Map.merge(filters, filter), source: source})
        assert {:ok, %{entries: []}} = Reservo.search(engine, :all, params)
      end
    end

    assert {:error, :invalid_query} =
             Reservo.search(engine, :all, %{query | filters: %{"other" => true}})

    args = %{resource_id: id, rate_plan_id: "crew", party_size: 4, window: query.window}

    assert {:error, :invalid_duration} =
             Reservo.confirm(engine, %{args | window: %{from: date, to: Date.add(date, 6)}})

    assert {:ok, %{result: booking}} = Reservo.confirm(engine, args)
    assert booking.window == entry.window
    assert booking.quote.total == entry.total
    assert :ok = Index.reload(engine.index)
    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, query)

    assert {:ok, %{source: :storage, entries: []}} =
             Reservo.search(engine, :all, Map.put(query, :source, :storage))
  end

  test "decimal attributes support equality, membership and ranges on both sources", %{
    engine: engine
  } do
    input = %Input{capacity: 8, time_zone: "Etc/UTC", attributes: %{"length" => 12.5}}
    {:ok, _} = Reservo.register_resource(engine, input, id: "decimal")

    {:ok, _} =
      Reservo.put_rate_plan(engine, "decimal", "regular", %{currency: "EUR", amount: 100})

    {window, pairs} = start_index(engine, "decimal")

    for predicate <- [12.5, {:in, [10, 12.5]}, {:gte, 12.4}, {:lte, 12.6}] do
      query = %{window: window, filters: %{"length" => predicate}}

      assert {:ok, %{source: :storage, entries: [_] = expected}} =
               Reservo.search(engine, pairs, Map.put(query, :source, :storage))

      assert {:ok, %{source: :index, entries: ^expected}} = Reservo.search(engine, pairs, query)
    end
  end

  test "transaction reads see their own booking while other readers keep the committed index", %{
    engine: engine
  } do
    id = "uncommitted"
    input = %Input{capacity: 8, time_zone: "Etc/UTC"}
    {:ok, _} = Reservo.register_resource(engine, input, id: id)
    {:ok, _} = Reservo.put_rate_plan(engine, id, "regular", %{currency: "EUR", amount: 100})
    {window, pairs} = start_index(engine, id)
    query = %{window: window}
    read = fn -> Reservo.search(engine, pairs, query) end
    assert {:ok, %{source: :index, entries: [_]}} = read.()

    assert {:error, :rollback_probe} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")

               assert {:ok, _} =
                        Reservo.confirm(engine, %{
                          resource_id: id,
                          rate_plan_id: "regular",
                          party_size: 1,
                          window: window
                        })

               assert {:ok, %{source: :storage, entries: []}} = read.()
               assert {:ok, false} = Reservo.any_available?(engine, pairs, query)
               assert {:ok, %{source: :index, entries: [_]}} = Task.await(Task.async(read))
               {:error, :rollback_probe}
             end)

    assert {:ok, %{source: :index, entries: [_]}} = read.()
  end

  test "a move refreshes both seasonal calendars and an older notification cannot undo it", %{
    engine: engine
  } do
    from = Date.add(Date.utc_today(), 7)
    to = Date.add(from, 2)
    {:ok, window} = Window.from_dates(from, to, "Europe/Rome")
    pairs = [{"origin", "seasonal"}, {"destination", "seasonal"}]

    for {id, plan} <- pairs do
      input = %Input{capacity: 8, time_zone: "Europe/Rome"}
      {:ok, _} = Reservo.register_resource(engine, input, id: id)

      {:ok, _} =
        Reservo.put_rate_plan(engine, id, plan, %{
          currency: "EUR",
          unit: :day,
          amount: 10_000,
          seasons: [%{from: from, to: Date.add(from, 1), amount: 20_000}],
          extras: [%{id: "meal", amount: 500, unit: :person}]
        })
    end

    query = %{window: window, party_size: 2, extras: ["meal"]}
    args = Map.merge(query, %{resource_id: "origin", rate_plan_id: "seasonal"})
    {:ok, %{result: booking, events: [first]}} = Reservo.confirm(engine, args)
    assert booking.quote.total.amount == 31_000

    start_supervised!({Index, engine: engine})
    :ok = Index.reload(engine.index)
    assert_available(engine, pairs, query, "destination")
    %{generation: generation} = Index.status(engine.index)

    assert {:ok, %{events: [%{changes: [_, _]}], result: moved}} =
             Reservo.reschedule(engine, booking.id, 1, %{
               resource_id: "destination",
               party_size: 3
             })

    assert moved.quote.total.amount == 31_500
    await_generation(engine.index, generation, System.monotonic_time(:millisecond) + 2_000)
    assert :ok = Reservo.dispatch(engine, first)
    assert Index.status(engine.index).ready?
    assert_available(engine, pairs, query, "origin")
  end

  defp assert_available(engine, pairs, query, id) do
    assert {:ok,
            %{source: :index, entries: [%{resource_id: ^id, total: %{amount: 31_000}}] = entries}} =
             Reservo.search(engine, pairs, query)

    assert {:ok, %{source: :storage, entries: ^entries}} =
             Reservo.search(engine, pairs, Map.put(query, :source, :storage))
  end

  defp start_index(engine, id) do
    start_supervised!({Index, engine: engine})
    :ok = Index.reload(engine.index)
    tomorrow = Date.add(Date.utc_today(), 1)
    {:ok, window} = Window.from_dates(tomorrow, Date.add(tomorrow, 1), "Etc/UTC")
    {window, [{id, "regular"}]}
  end

  defp await_generation(index, original_generation, deadline) do
    case Index.status(index) do
      %{ready?: true, generation: generation} when generation != original_generation ->
        :ok

      _status ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("projection did not refresh")

        Process.sleep(5)
        await_generation(index, original_generation, deadline)
    end
  end
end
