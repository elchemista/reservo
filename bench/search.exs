Code.require_file("support.exs", __DIR__)

defmodule Reservo.Bench.Search do
  alias Reservo.Bench.{Repo, Support}

  @snapshot_timeout :timer.minutes(5)

  def run(counts, samples) when is_integer(samples) and samples > 0 do
    {:ok, _} = Support.start_repo(pool_size: 4)

    IO.inspect(Map.put(Support.environment(), :samples_per_page_and_source, samples),
      label: "Environment"
    )

    Enum.each(counts, &measure(&1, samples))
  end

  defp measure(count, samples) do
    Support.with_inventory(count, fn engine, _prefix ->
      {:ok, index} = Reservo.Index.start_link(engine: engine, interval: 600_000, fields: ["type"])

      try do
        measure_index(engine, count, samples)
      after
        GenServer.stop(index)
      end
    end)
  end

  defp measure_index(engine, count, count_samples) do
    date = Date.add(Date.utc_today(), 3)
    {:ok, window} = Reservo.Window.from_dates(date, Date.add(date, 1), "Etc/UTC")
    query = %{window: window, filters: %{"type" => 1}, sort: :total}
    {first_us, first_queries, first} = sample(engine, :all, Map.put(query, :limit, 10))
    {reload_us, :ok} = :timer.tc(fn -> Reservo.Index.reload(engine.index, @snapshot_timeout) end)

    IO.inspect(%{
      resources: count,
      first_search: {first_us, first_queries, first.source},
      initial_reload_wait_us: reload_us,
      ets_bytes: Reservo.Index.status(engine.index).bytes
    })

    for {name, selection, params} <- scenarios(query, count) do
      compare_sources(engine, name, selection, params, count_samples)
    end
  end

  defp scenarios(query, count) do
    select =
      1..count//(div(count, 100) + 1)
      |> Enum.take(100)
      |> Enum.map(&{Integer.to_string(&1), "standard"})

    partner_query =
      query
      |> Map.drop([:filters])
      |> Map.merge(%{
        limit: 10,
        party_size: 4,
        max_total: %{amount: 10_000 + div(count, 2), currency: "EUR"}
      })

    [
      {:catalog_page_10, :all, Map.put(query, :limit, 10)},
      {:catalog_page_50, :all, Map.put(query, :limit, 50)},
      {:partner_selection, select, partner_query},
      {:empty_capacity, :all, Map.merge(query, %{limit: 10, party_size: 9})}
    ]
  end

  defp compare_sources(engine, name, selection, indexed, count_samples) do
    database = Map.put(indexed, :source, :storage)
    {_, _, direct} = sample(engine, selection, database)
    {_, 0, cached} = sample(engine, selection, indexed)
    true = cached.source == :index
    true = direct.entries == cached.entries
    true = direct.quote_required == cached.quote_required
    true = is_nil(direct.next_cursor) == is_nil(cached.next_cursor)

    for {source, input} <- [postgres: database, ets: indexed] do
      samples = for _ <- 1..count_samples, do: sample(engine, selection, input)
      times = samples |> Enum.map(&elem(&1, 0)) |> Enum.sort()

      IO.inspect(%{
        scenario: name,
        source: source,
        matches_on_page: length(direct.entries),
        p50_us: percentile(times, 50),
        p95_us: percentile(times, 95),
        queries: samples |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join(",")
      })
    end
  end

  defp percentile(times, percent), do: Enum.at(times, div(length(times) * percent + 99, 100) - 1)

  defp sample(engine, selection, query) do
    key = {__MODULE__, make_ref()}
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :telemetry.attach(key, event, &__MODULE__.observe_query/4, {self(), key})

    try do
      {latency, {:ok, result}} = :timer.tc(fn -> Reservo.search(engine, selection, query) end)
      {latency, count_queries(key, 0), result}
    after
      :telemetry.detach(key)
    end
  end

  def observe_query(_event, _metrics, _metadata, {caller, key}) do
    if self() == caller, do: send(caller, {key, :sql})
    :ok
  end

  defp count_queries(key, count) do
    receive do
      {^key, :sql} -> count_queries(key, count + 1)
    after
      0 -> count
    end
  end
end

sizes =
  case System.argv() do
    [] -> [1_000, 10_000, 100_000]
    sizes -> Enum.map(sizes, &String.to_integer/1)
  end

samples = System.get_env("RESERVO_BENCH_SAMPLES", "20") |> String.to_integer()
Reservo.Bench.Search.run(sizes, samples)
