defmodule Reservo.SearchIndexTest do
  use ExUnit.Case, async: true

  alias Reservo.{Index, Resource.Input, Window}
  alias Reservo.Storage.Memory

  defmodule ObservedStore do
    @moduledoc false
    @behaviour Reservo.Storage

    @impl true
    def snapshot({store, observer}, read) do
      send(observer, {:storage_snapshot, self()})
      Memory.snapshot(store, read)
    end

    @impl true
    def commit({store, _observer}, changes), do: Memory.commit(store, changes)

    @impl true
    defdelegate fetch(reader, key), to: Memory

    @impl true
    defdelegate scan(reader, selector, page), to: Memory

    @impl true
    defdelegate load(reader, ids, slice), to: Memory
  end

  setup do
    store = start_supervised!(Memory)
    id = {:search_index_test, make_ref()}
    engine = Reservo.new(id: id, index: id, storage: {ObservedStore, {store, self()}})
    tomorrow = Date.add(Date.utc_today(), 1)
    {:ok, window} = Window.from_dates(tomorrow, Date.add(tomorrow, 1), "Etc/UTC")
    %{engine: engine, window: window}
  end

  test "index and storage agree on authorization pairs, filter values and page order", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"local", 200_000}, {"guest", 100}])
    resource(engine, "boat-b", 10, "Sorrento", [{"guest", 190_000}])
    resource(engine, "boat-c", 4, "Sorrento", [{"local", 90_000}])
    resource(engine, "boat-d", 8, "Sorrento", [{"local", nil}])
    resource(engine, "boat-e", 8, "Napoli", [{"local", 70_000}])

    selection = [
      {"boat-a", "local"},
      {"boat-b", "guest"},
      {"boat-c", "local"},
      {"boat-d", "local"},
      {"boat-e", "local"}
    ]

    query = %{
      window: window,
      party_size: 8,
      filters: %{"departure" => "Sorrento", "cabins" => {:gte, 2}},
      max_total: %{amount: 200_000, currency: "EUR"},
      sort: :total,
      limit: 1
    }

    assert {:ok, %{source: :storage} = direct} = Reservo.search(engine, selection, query)
    assert ids(direct.entries) == [{"boat-b", "guest"}]
    assert is_binary(direct.next_cursor)
    warm_index(engine)

    caller = self()
    drain_snapshot_notifications()

    assert {:ok, %{source: :index} = indexed} = Reservo.search(engine, selection, query)
    assert indexed.entries == direct.entries
    refute_receive {:storage_snapshot, ^caller}, 0

    assert {:ok, %{source: :index} = second} =
             Reservo.search(engine, selection, Map.put(query, :cursor, indexed.next_cursor))

    assert ids(second.entries) == [{"boat-a", "local"}]

    assert {:ok, %{source: :index, entries: [], next_cursor: nil} = last} =
             Reservo.search(engine, selection, Map.put(query, :cursor, second.next_cursor))

    assert ids(last.quote_required) == [{"boat-d", "local"}]

    assert {:error, :invalid_cursor} =
             Reservo.search(
               engine,
               [{"boat-a", "local"}],
               Map.put(query, :cursor, indexed.next_cursor)
             )

    assert {:ok, %{source: :storage} = direct_second} =
             Reservo.search(engine, selection, Map.put(query, :cursor, direct.next_cursor))

    assert direct_second.entries == second.entries
  end

  test "a decimal attribute remains searchable in an indexed field", %{
    engine: engine,
    window: window
  } do
    input = %Input{capacity: 8, time_zone: "Etc/UTC", attributes: %{"length" => 12.5}}
    {:ok, _} = Reservo.register_resource(engine, input, id: "boat-a")

    {:ok, _} =
      Reservo.put_rate_plan(engine, "boat-a", "local", %{currency: "EUR", amount: 200_000})

    warm_index(engine)

    for predicate <- [12.5, {:in, [12, 12.5]}] do
      query = %{window: window, filters: %{"length" => predicate}}
      assert {:ok, %{source: :index, entries: [_]}} = Reservo.search(engine, :all, query)
    end
  end

  test "invalid filter data cannot turn equality into another operator", %{
    engine: engine,
    window: window
  } do
    for value <- [{:eq, {:gte, 2}}, {:eq, {:in, [2, 3]}}, "bad" <> <<0>>] do
      query = %{window: window, filters: %{"cabins" => value}}
      assert {:error, :invalid_query} = Reservo.search(engine, :all, query)
    end
  end

  test "a cursor with trailing data is rejected before reading", %{engine: engine, window: window} do
    resource(engine, "boat-a", 8, "Sorrento", [{"local", 200_000}, {"guest", 100}])
    query = %{window: window, limit: 1}
    {:ok, %{next_cursor: cursor}} = Reservo.search(engine, :all, query)

    assert {:ok, %{entries: [%{rate_plan_id: "local"}], next_cursor: nil}} =
             Reservo.search(engine, :all, Map.put(query, :cursor, cursor))

    binary = Base.url_decode64!(cursor, padding: false)
    invalid = Base.url_encode64(binary <> "suffix", padding: false)

    assert {:error, :invalid_cursor} =
             Reservo.search(engine, :all, Map.put(query, :cursor, invalid))
  end

  test "a committed change invalidates reads even when its notification is still queued", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"local", 200_000}])
    warm_index(engine)
    [{owner, _}] = Registry.lookup(Reservo.Index.Registry, engine.index)
    :ok = :sys.suspend(owner)

    receipt =
      try do
        assert {:ok, receipt} = Reservo.block(engine, "boat-a", window)

        assert {:ok, %{source: :storage, entries: []}} =
                 Reservo.search(engine, :all, %{window: window})

        receipt
      after
        :ok = :sys.resume(owner)
      end

    await(fn -> Index.status(engine.index).ready? end)
    assert :ok = Reservo.dispatch(engine, hd(receipt.events))
    assert Index.status(engine.index).ready?

    assert {:ok, %{source: :index, entries: []}} =
             Reservo.search(engine, :all, %{window: window})
  end

  test "status and reads agree on a generation past its maximum age", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"local", 200_000}])
    warm_index(engine, max_age: 100)
    Process.sleep(110)
    assert {:ok, %{source: :storage}} = Reservo.search(engine, :all, %{window: window})
    refute Index.status(engine.index).ready?
  end

  test "registering an existing stable id does not retry the same conflict", %{engine: engine} do
    input = %Input{capacity: 8, time_zone: "Etc/UTC"}
    {:ok, _} = Reservo.register_resource(engine, input, id: "taken")
    caller = self()
    drain_snapshot_notifications()
    assert {:error, :already_exists} = Reservo.register_resource(engine, input, id: "taken")
    assert_receive {:storage_snapshot, ^caller}, 0
    refute_receive {:storage_snapshot, ^caller}, 0
  end

  test "the indexed capacity limit follows resource updates and deactivation", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"local", 200_000}])
    warm_index(engine)
    query = %{window: window, party_size: 9}

    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, query)
    {:ok, before} = Reservo.get_resource(engine, "boat-a")

    {:ok, %{result: updated}} =
      Reservo.update_resource(engine, before.id, before.revision, %Input{
        capacity: 9,
        time_zone: before.time_zone,
        attributes: before.attributes
      })

    assert :ok = Index.reload(engine.index)

    assert {:ok, %{source: :index, entries: [%{resource_id: "boat-a"}]}} =
             Reservo.search(engine, :all, query)

    assert {:ok, _} = Reservo.deactivate_resource(engine, updated.id, updated.revision)
    assert :ok = Index.reload(engine.index)
    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, query)
  end

  test "committed events update the index and invalidate an old cursor", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"local", 180_000}])
    resource(engine, "boat-b", 8, "Sorrento", [{"local", 190_000}])
    warm_index(engine)
    original_generation = Index.status(engine.index).generation
    query = %{window: window, party_size: 8, limit: 1}
    assert {:ok, %{source: :index, next_cursor: cursor}} = Reservo.search(engine, :all, query)
    assert is_binary(cursor)
    assert :ok = Reservo.subscribe(engine, {:resource, "boat-a"})

    assert {:ok, receipt} =
             Reservo.confirm(engine, %{
               resource_id: "boat-a",
               rate_plan_id: "local",
               window: window,
               party_size: 8,
               caller_id: "search-test",
               command_id: "reservation-1"
             })

    index_id = engine.id
    revision = receipt.revisions["boat-a"]
    assert_receive {:reservo, ^index_id, {:resource, "boat-a"}, ^revision}

    await(fn ->
      status = Index.status(engine.index)
      status.ready? and status.generation != original_generation
    end)

    assert {:ok, %{source: :index} = page} = Reservo.search(engine, :all, query)
    assert ids(page.entries) == [{"boat-b", "local"}]

    assert {:error, :invalid_cursor} =
             Reservo.search(engine, :all, Map.put(query, :cursor, cursor))

    assert {:ok, _} = Reservo.cancel(engine, receipt.result.id, receipt.result.version)

    await(fn ->
      case Reservo.search(engine, :all, query) do
        {:ok, %{source: :index, entries: [%{resource_id: "boat-a"}]}} -> true
        _ -> false
      end
    end)
  end

  test "an out of horizon read falls back and alternatives preserve all filters", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"standard", 180_000}])
    resource(engine, "boat-b", 7, "Sorrento", [{"standard", 175_000}])
    resource(engine, "boat-c", 8, "Sorrento", [{"standard", 210_000}])
    assert {:ok, _} = Reservo.block(engine, "boat-a", window)
    warm_index(engine, horizon_days: 5)

    query = %{
      window: window,
      party_size: 8,
      max_total: %{currency: "EUR", amount: 200_000},
      filters: %{"departure" => "Sorrento"}
    }

    assert {:ok, false} = Reservo.any_available?(engine, :all, query)

    assert {:ok, [%{entry: entry, window: alternative, source: :index}]} =
             Reservo.alternatives(engine, :all, Map.put(query, :flexibility, %{after_days: 1}))

    assert entry.resource_id == "boat-a"
    assert DateTime.diff(alternative.from, window.from, :second) == 86_400

    assert DateTime.diff(alternative.to, alternative.from) ==
             DateTime.diff(window.to, window.from)

    {:ok, outside} = Window.shift_days(window, "Etc/UTC", 8)

    assert {:ok, %{source: :storage} = page} =
             Reservo.search(engine, :all, %{query | window: outside})

    assert ids(page.entries) == [{"boat-a", "standard"}]
  end

  test "a reload requested during a targeted update also picks up silent commits", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"standard", 180_000}])
    resource(engine, "boat-b", 8, "Sorrento", [{"standard", 160_000}])
    warm_index(engine)
    silent = %{engine | dispatch: :deferred}
    {:ok, %{events: [event]}} = Reservo.block(silent, "boat-a", window)
    {:ok, _} = Reservo.block(silent, "boat-b", window)

    {ObservedStore, {store, _}} = engine.storage
    [{owner, _}] = Registry.lookup(Reservo.Index.Registry, engine.index)
    :ok = :sys.suspend(store)

    reload =
      try do
        :ok = Reservo.dispatch(engine, event)
        await(fn -> Index.status(engine.index).refreshing? end)
        task = Task.async(fn -> Index.reload(engine.index) end)
        await(fn -> :sys.get_state(owner).waiters != [] end)
        task
      after
        :ok = :sys.resume(store)
      end

    assert :ok = Task.await(reload)
    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, %{window: window})
  end

  @tag capture_log: true
  test "a crash during warm-up leaves reads on storage until a successful reload", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"standard", 180_000}])
    {:ok, %{events: [event]}} = Reservo.block(%{engine | dispatch: :deferred}, "boat-a", window)
    {ObservedStore, {store, _}} = engine.storage
    drain_snapshot_notifications()
    :ok = :sys.suspend(store)

    try do
      start_supervised!({Index, engine: engine, interval: 120_000})
      assert_receive {:storage_snapshot, worker}, 1_000
      :ok = Reservo.dispatch(engine, event)

      assert %{ready?: false, refreshing?: true, generation: nil, resource_count: 0} =
               Index.status(engine.index)

      Process.exit(worker, :kill)
      await(fn -> not Index.status(engine.index).refreshing? end)
    after
      :ok = :sys.resume(store)
    end

    assert %{ready?: false, generation: nil} = Index.status(engine.index)

    assert {:ok, %{source: :storage, entries: []}} =
             Reservo.search(engine, :all, %{window: window})

    assert :ok = Index.reload(engine.index)
    assert %{ready?: true, resource_count: 1} = Index.status(engine.index)
    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, :all, %{window: window})
  end

  test "a multi-page rebuild preserves unchanged offers and picks up silent additions", %{
    engine: engine,
    window: window
  } do
    silent = %{engine | dispatch: :deferred}
    resource(silent, "a-first", 8, "Sorrento", [{"standard", 180_000}])
    resource(silent, "z-last", 8, "Napoli", [{"standard", 120_000}])
    warm_index(engine)
    original = Index.status(engine.index).generation

    # Cross the 512-row scan boundary and the 128-row incremental refresh limit.
    for i <- 1..511 do
      resource(silent, "new-#{i}", 4, "Napoli", [])
    end

    resource(silent, "new-offer", 8, "Roma", [{"standard", 140_000}])

    assert :ok = Index.reload(engine.index)
    assert %{ready?: true, resource_count: 514, generation: current} = Index.status(engine.index)
    refute current == original

    assert {:ok, %{source: :index, entries: entries}} =
             Reservo.search(engine, :all, %{window: window, sort: :total})

    assert ids(entries) == [
             {"z-last", "standard"},
             {"new-offer", "standard"},
             {"a-first", "standard"}
           ]

    assert {:ok, %{entries: ^entries}} =
             Reservo.search(engine, :all, %{window: window, sort: :total, source: :storage})
  end

  test "full reconciliation catches changes without local events", %{
    engine: engine,
    window: window
  } do
    resource(engine, "boat-a", 8, "Sorrento", [{"standard", 180_000}])
    warm_index(engine)

    query = %{window: window, party_size: 8}

    assert {:ok, %{source: :index, entries: [%{total: %{amount: 180_000}}]}} =
             Reservo.search(engine, :all, query)

    silent_engine = %{engine | dispatch: :deferred}

    assert {:ok, _} =
             Reservo.put_rate_plan(
               silent_engine,
               "boat-a",
               "standard",
               %{currency: "EUR", unit: :day, amount: 220_000},
               expected_version: 1
             )

    assert :ok = Index.reload(engine.index)

    assert {:ok, %{source: :index, entries: [%{total: %{amount: 220_000}, rate_plan_version: 2}]}} =
             Reservo.search(engine, :all, query)
  end

  defp resource(engine, id, capacity, departure, rates) do
    assert {:ok, _} =
             Reservo.register_resource(
               engine,
               %Input{capacity: capacity, time_zone: "Etc/UTC", attributes: %{"cabins" => 2}},
               id: id
             )

    for {rate, amount} <- rates do
      assert {:ok, _} =
               Reservo.put_rate_plan(engine, id, rate, %{
                 currency: "EUR",
                 unit: :day,
                 amount: amount,
                 attributes: %{"departure" => departure}
               })
    end
  end

  defp warm_index(engine, opts \\ []) do
    index =
      start_supervised!({
        Index,
        [engine: engine, fields: ["departure", "length"], interval: :timer.minutes(2)] ++ opts
      })

    assert :ok = Index.reload(engine.index)
    assert %{ready?: true, bytes: bytes} = Index.status(engine.index)
    assert bytes > 0

    tables = Enum.filter(:ets.all(), &(:ets.info(&1, :owner) == index))
    assert length(tables) >= 3
    assert Enum.all?(tables, &(:ets.info(&1, :protection) == :protected))
    assert Enum.all?(tables, &(:ets.info(&1, :compressed) == true))
  end

  defp ids(entries), do: Enum.map(entries, &{&1.resource_id, &1.rate_plan_id})

  defp await(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 2_000

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("index did not update")

      true ->
        Process.sleep(10)
        await(fun, deadline)
    end
  end

  defp drain_snapshot_notifications do
    receive do
      {:storage_snapshot, _pid} -> drain_snapshot_notifications()
    after
      0 -> :ok
    end
  end
end
