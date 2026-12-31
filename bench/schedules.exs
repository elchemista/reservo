Code.require_file("support.exs", __DIR__)

defmodule Reservo.Bench.Schedules do
  alias Reservo.Bench.Support
  alias Reservo.{Index, RatePlan, Resource, Resource.Input}

  @fields ["cabins", "equipment"]
  @repeats 11

  def run(count) do
    {:ok, _} = Support.start_repo(pool_size: 4)
    today = Date.utc_today()
    saturday = Date.add(today, 7 + Integer.mod(6 - Date.day_of_week(today), 7))
    week = %{from: saturday, to: Date.add(saturday, 7)}

    queries = [
      unavailable: %{window: %{week | to: Date.add(saturday, 6)}},
      charter: %{window: week},
      arrival: %{window: Map.put(week, :check_in_time, "14:05")},
      both_times: %{window: Map.merge(week, %{check_in_time: "14:05", check_out_time: "08:05"})},
      filtered: %{
        window: week,
        filters: %{"cabins" => {:gte, 3}, "equipment" => {:contains_all, ["gps", "wifi"]}}
      }
    ]

    Support.with_inventory(count, [fixture: &fixture/1], fn engine, _ ->
      IO.inspect({Support.environment(), count, @repeats})

      reference =
        Map.new(queries, fn {name, query} ->
          {us, page} = :timer.tc(fn -> read(engine, :storage, query) end)
          IO.inspect({:storage, name, us, length(page.entries)})
          {name, comparable(page)}
        end)

      for schedule <- [false, true] do
        settings = [
          fields: @fields,
          schedule: schedule,
          interval: 600_000,
          horizon_months: 6,
          history_days: 0,
          time_zone: "Europe/Rome"
        ]

        indexed = Reservo.new(storage: engine.storage, id: engine.id, index: settings)
        measure(indexed, queries, reference)
      end
    end)
  end

  defp fixture(n) do
    id = Integer.to_string(n)
    day = 1 + rem(n, 7)
    equipment = if rem(n, 3) == 0, do: ["gps", "wifi"], else: ["gps"]

    input = %Input{
      capacity: 8,
      time_zone: "Europe/Rome",
      rules: %{
        allowed_start_days: [day],
        allowed_end_days: [day],
        minimum_nights: 7,
        check_in_time: Time.add(~T[14:00:00], rem(n, 240), :minute),
        check_out_time: Time.add(~T[08:00:00], rem(n, 121), :minute)
      },
      attributes: %{"cabins" => 1 + rem(n, 4), "equipment" => equipment}
    }

    {:ok, resource} = Resource.cast(id, 2, input)

    {:ok, plan} =
      RatePlan.cast(id, "charter", 1, %{currency: "EUR", unit: :week, amount: 300_000 + n})

    {resource, plan}
  end

  defp measure(engine, queries, reference) do
    {:ok, pid} = Index.start_link(engine: engine)

    try do
      :ok = Index.reload(engine.index)
      IO.inspect(Map.take(Index.status(engine.index), [:schedule, :bytes, :resource_count]))

      for {name, query} <- queries do
        results =
          for _ <- 1..@repeats do
            {us, page} = :timer.tc(fn -> read(engine, :index, query) end)
            if comparable(page) != reference[name], do: raise("result mismatch")
            us
          end

        IO.inspect(
          {:index, name, :candidates, count_candidates(engine, query), :median_us,
           results |> Enum.sort() |> Enum.at(div(@repeats, 2))}
        )
      end
    after
      GenServer.stop(pid)
    end
  end

  defp count_candidates(engine, params) do
    {:ok, query} = Reservo.Search.Query.cast(engine, :all, params)
    bounds = Reservo.Window.Request.bounds(query.window)
    {:ok, count, _, _} = Index.read(engine, bounds, query, 0, fn _item, n -> {:cont, n + 1} end)
    count
  end

  defp read(engine, source, query) do
    query = if source == :storage, do: Map.put(query, :source, :storage), else: query
    {:ok, %{source: ^source} = page} = Reservo.search(engine, :all, query)
    page
  end

  defp comparable(page), do: {page.entries, page.quote_required, not is_nil(page.next_cursor)}
end

count = System.argv() |> List.first("20000") |> String.to_integer()
Reservo.Bench.Schedules.run(count)
