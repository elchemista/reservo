defmodule Reservo.ExtendedSearchTest do
  use ExUnit.Case, async: true
  alias Reservo.{Index, Resource.Input, Selection, Storage.Memory}

  defmodule Geo do
    @behaviour Selection
    @impl true
    def member?(table, resource, plan), do: :ets.member(table, {resource, plan})
  end

  setup do
    store = start_supervised!(Memory)
    engine = Reservo.new(storage: {Memory, store}, index: true, allowed_filters: ~w(kind tags))
    first = Date.add(Date.utc_today(), 2)
    window = %{from: first, to: Date.add(first, 1)}

    for id <- ["a", "b"] do
      input = %Input{
        capacity: 3,
        time_zone: "Etc/UTC",
        attributes: %{"kind" => "boat", "tags" => ["gps"]}
      }

      {:ok, _} = Reservo.register_resource(engine, input, id: id)
      {:ok, _} = Reservo.put_rate_plan(engine, id, "main", %{amount: 100, currency: "EUR"})
    end

    start_supervised!({Index, engine: engine})
    :ok = Index.reload(engine.index)
    [engine: engine, window: window]
  end

  test "external membership is enforced for facets, prices and alternatives", %{
    engine: engine,
    window: window
  } do
    table = :ets.new(:geo, [:set])
    :ets.insert(table, {{"b", "main"}})
    selection = Selection.new(Geo, table, "sorrento-v1", %{"kind" => "boat"})

    for source <- [:auto, :storage] do
      opts = %{source: source, facets: ["kind"]}

      assert {:ok, %{entries: [%{resource_id: "b"}], facets: %{"kind" => %{"boat" => 1}}}} =
               Reservo.catalog(engine, selection, opts)

      opts = Map.merge(opts, %{window: window, flexibility: %{after_days: 1}})

      assert {:ok, [%{entry: %{resource_id: "b"}}]} =
               Reservo.alternatives(engine, selection, opts)
    end

    :ets.delete(table)
    assert {:error, :invalid_selection} = Reservo.catalog(engine, selection)
    assert {:error, :invalid_selection} = Reservo.catalog(engine, selection, %{source: :storage})
  end

  test "invalid ranges, currency mismatches and hidden fields are rejected", %{
    engine: engine,
    window: window
  } do
    for extra <- [
          %{filters: %{"kind" => {:between, 5, 4}}},
          %{filters: %{"tags" => {:contains_any, []}}},
          %{facets: ["private"]},
          %{min_total: %{amount: 50, currency: "USD"}, max_total: %{amount: 90, currency: "EUR"}}
        ] do
      assert {:error, :invalid_query} =
               Reservo.search(engine, :all, Map.put(extra, :window, window))
    end

    assert {:error, :invalid_query} = Reservo.catalog(engine, :all, %{window: window})

    assert {:error, :invalid_query} =
             Reservo.catalog(engine, :all, %{min_total: %{amount: 5, currency: "EUR"}})
  end

  test "temporary occupancy expires in a warm index without an event or reload", %{
    engine: engine,
    window: window
  } do
    expiry = DateTime.add(DateTime.utc_now(), 500, :millisecond)

    input = %{
      window: window,
      resource_id: "a",
      rate_plan_id: "main",
      party_size: 1,
      expires_at: expiry
    }

    assert {:ok, %{result: hold}} = Reservo.hold(engine, input)
    :ok = Index.reload(engine.index)
    generation = Index.status(engine.index).generation
    query = %{window: window, now: DateTime.utc_now()}
    pairs = [{"a", "main"}]
    assert {:ok, %{source: :index, entries: []}} = Reservo.search(engine, pairs, query)
    Process.sleep(max(0, DateTime.diff(expiry, DateTime.utc_now(), :millisecond) + 5))
    assert {:ok, %{source: :index, entries: [_]}} = Reservo.search(engine, pairs, query)
    assert generation == Index.status(engine.index).generation
    assert {:ok, [%{status: :expired}]} = Reservo.list_bookings(engine, "a", hold.window)
    assert {:ok, _} = Reservo.confirm(engine, Map.delete(input, :expires_at))
  end
end
