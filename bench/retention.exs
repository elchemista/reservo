Code.require_file("support.exs", __DIR__)

defmodule Reservo.Bench.Retention do
  alias Reservo.Bench.Support
  alias Reservo.{Index, RatePlan, Resource, Resource.Input}

  def run(count) do
    {:ok, _} = Support.start_repo(pool_size: 4)
    today = Date.utc_today()
    opts = [fixture: &fixture(&1, today)]

    Support.with_inventory(count, opts, fn engine, _ ->
      date = Date.add(today, 15)
      query = %{window: %{from: date, to: Date.add(date, 7)}}

      {:ok, %{entries: expected}} =
        Reservo.search(engine, :all, Map.put(query, :source, :storage))

      for policy <- [
            [history_days: 180, horizon_months: 18],
            [history_days: 0, horizon_months: 6]
          ] do
        settings = [interval: 600_000, time_zone: "Etc/UTC"] ++ policy
        indexed = Reservo.new(storage: engine.storage, id: engine.id, index: settings)
        {:ok, pid} = Index.start_link(engine: indexed)

        try do
          :ok = Index.reload(indexed.index)
          {:ok, %{source: :index, entries: ^expected}} = Reservo.search(indexed, :all, query)

          IO.inspect(
            Map.take(Index.status(indexed.index), [
              :retention,
              :bytes,
              :resource_count,
              :omitted_count
            ])
          )
        after
          GenServer.stop(pid)
        end
      end
    end)
  end

  defp fixture(n, today) do
    id = Integer.to_string(n)

    limits =
      case rem(n, 4) do
        0 -> %{available_until: Date.add(today, -30)}
        1 -> %{available_from: Date.shift(today, month: 8)}
        _ -> %{}
      end

    rules = Map.merge(limits, %{check_in_time: "16:00", check_out_time: "09:00"})

    input = %Input{
      capacity: 8,
      time_zone: "Etc/UTC",
      rules: rules,
      attributes: %{"kind" => "boat"}
    }

    {:ok, resource} = Resource.cast(id, 2, input)

    seasons =
      for offset <- [-3, 1, 9] do
        first = Date.shift(today, month: offset)
        %{from: first, to: Date.add(first, 15), amount: 350_000}
      end

    {:ok, plan} =
      RatePlan.cast(id, "base", 1, %{
        currency: "EUR",
        unit: :week,
        amount: 300_000,
        seasons: seasons
      })

    {resource, plan}
  end
end

count = System.argv() |> List.first("20000") |> String.to_integer()
Reservo.Bench.Retention.run(count)
