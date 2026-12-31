Code.require_file("support.exs", __DIR__)

defmodule Reservo.Bench.Projection do
  @moduledoc false

  alias Reservo.Bench.{Repo, Support}
  alias Reservo.Index
  alias Reservo.Resource.Input
  alias Reservo.Window

  @resource_id "1"
  @plan_id "standard"
  @selection [{@resource_id, @plan_id}]
  @reload_timeout :timer.minutes(5)
  @change_timeout :timer.seconds(30)
  @poll_interval_ms 5
  @periodic_interval_ms 3_000

  def run(count) when is_integer(count) and count > 0 do
    {:ok, _repo} = Support.start_repo()

    report(
      Map.merge(Support.environment(), %{resources: count, poll_interval_ms: @poll_interval_ms})
    )

    Support.with_inventory(count, &measure_inventory(&1, &2, count))
  end

  defp measure_inventory(engine, _prefix, count) do
    started = now()

    {:ok, index} =
      Index.start_link(engine: engine, interval: :timer.minutes(10), fields: ["type"])

    try do
      :ok = Index.reload(engine.index, @reload_timeout)
      %{resource_count: ^count, ready?: true, bytes: bytes} = Index.status(engine.index)
      report(%{operation: :initial_load, milliseconds: now() - started, ets_bytes: bytes})
      measure_updates(engine)
    after
      GenServer.stop(index)
    end

    measure_periodic_reconciliation(engine)
  end

  defp measure_updates(engine) do
    window = fixture_window()
    old_query = %{window: window, filters: %{"type" => 1}, limit: 1}
    new_query = %{old_query | filters: %{"type" => "projection-check"}}

    compare_pages(engine, @selection, old_query, {10_001, 1})
    compare_pages(engine, :all, new_query, :empty)
    change_attributes(engine, old_query, new_query)

    measure_event(engine, :price, @selection, new_query, {17_000, 2}, fn ->
      put_price(engine, 17_000, 1)
    end)

    reconcile_silent_price(engine, new_query)
    verify_rollback(engine, new_query)
    confirm_and_release(engine, new_query)
  end

  defp change_attributes(engine, old_query, new_query) do
    {:ok, resource} = Reservo.get_resource(engine, @resource_id)

    input = %Input{
      capacity: resource.capacity,
      time_zone: resource.time_zone,
      rules: resource.rules,
      attributes: %{"type" => "projection-check"}
    }

    measure_event(engine, :attributes, :all, new_query, {10_001, 1}, fn ->
      Reservo.update_resource(engine, @resource_id, resource.revision, input)
    end)

    compare_pages(engine, @selection, old_query, :empty)
  end

  defp reconcile_silent_price(engine, query) do
    %{generation: generation} = Index.status(engine.index)

    # A separate engine commits through the adapter. Raw SQL would bypass revisions.
    silent = %{engine | id: {engine.id, :silent_writer}, index: nil, dispatch: :deferred}

    {write_us, {:ok, %{result: %{version: 3}}}} =
      :timer.tc(fn -> put_price(silent, 21_000, 2) end)

    committed = now()

    %{source: :storage} = check_page(silent, @selection, query, {21_000, 3})
    %{source: :index} = check_page(engine, @selection, query, {17_000, 2})
    %{generation: ^generation} = Index.status(engine.index)

    reload_requested = now()
    :ok = Index.reload(engine.index, @reload_timeout)

    timings = %{generation: generation, committed: committed, write_us: write_us}
    metrics = observe(engine, @selection, query, {21_000, 3}, timings)

    report(
      Map.merge(metrics, %{
        operation: :silent_price_reconciliation,
        requested_reload_to_ready_ms: metrics.commit_to_ready_ms + committed - reload_requested
      })
    )
  end

  defp measure_periodic_reconciliation(engine) do
    {:ok, index} =
      Index.start_link(engine: engine, interval: @periodic_interval_ms, fields: ["type"])

    try do
      :ok = Index.reload(engine.index, @reload_timeout)
      :ok = Index.reload(engine.index, @reload_timeout)
      measure_silent_periodic_write(engine)
    after
      GenServer.stop(index)
    end
  end

  defp measure_silent_periodic_write(engine) do
    query = %{window: fixture_window(), filters: %{"type" => "projection-check"}, limit: 1}
    compare_pages(engine, @selection, query, {21_000, 3})
    %{generation: generation} = Index.status(engine.index)
    silent = %{engine | id: {engine.id, :periodic_writer}, index: nil, dispatch: :deferred}

    {write_us, {:ok, %{result: %{version: 4}}}} =
      :timer.tc(fn -> put_price(silent, 25_000, 3) end)

    timings = %{generation: generation, committed: now(), write_us: write_us}

    metrics = observe(engine, @selection, query, {25_000, 4}, timings)

    report(
      Map.merge(metrics, %{
        operation: :silent_price_periodic_reconciliation,
        reconciliation_interval_ms: @periodic_interval_ms
      })
    )
  end

  defp fixture_window do
    day = Date.add(Date.utc_today(), 3)
    {:ok, window} = Window.from_dates(day, Date.add(day, 1), "Etc/UTC")
    window
  end

  defp verify_rollback(engine, query) do
    %{generation: generation} = Index.status(engine.index)

    {:error, :rollback_probe} =
      Repo.transact(fn ->
        Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        {:ok, %{events: [event], result: %{version: 4}}} = put_price(engine, 99_999, 3)
        {:error, :uncommitted_event} = Reservo.dispatch(engine, event)
        %{source: :storage} = check_page(engine, @selection, query, {99_999, 4})
        # A separate reader must still observe the last committed tariff.
        reader = Task.async(fn -> check_page(engine, @selection, query, {21_000, 3}) end)
        %{source: :index} = Task.await(reader)
        {:error, :rollback_probe}
      end)

    %{generation: ^generation, ready?: true} = Index.status(engine.index)
    :ok = Index.reload(engine.index, @reload_timeout)
    %{generation: ^generation, ready?: true} = Index.status(engine.index)
    compare_pages(engine, @selection, query, {21_000, 3})
    report(%{operation: :outer_transaction_rollback, generation_unchanged: true, parity: true})
  end

  defp confirm_and_release(engine, query) do
    receipt =
      measure_event(engine, :confirm, @selection, query, :empty, fn ->
        Reservo.confirm(engine, %{
          resource_id: @resource_id,
          rate_plan_id: @plan_id,
          rate_plan_version: 3,
          expected_total: %{amount: 21_000, currency: "EUR"},
          window: query.window,
          party_size: 1,
          caller_id: "projection-benchmark",
          command_id: "confirm-1"
        })
      end)

    booking = receipt.result

    measure_event(engine, :release, @selection, query, {21_000, 3}, fn ->
      Reservo.cancel(engine, booking.id, booking.version,
        caller_id: "projection-benchmark",
        command_id: "release-1"
      )
    end)
  end

  defp put_price(engine, amount, version) do
    Reservo.put_rate_plan(
      engine,
      @resource_id,
      @plan_id,
      %{currency: "EUR", unit: :day, amount: amount},
      expected_version: version
    )
  end

  defp measure_event(engine, operation, selection, query, expected, write) do
    %{generation: generation} = Index.status(engine.index)
    {write_us, {:ok, %{events: [event]} = receipt}} = :timer.tc(write)
    committed = now()
    [%{resource_id: @resource_id}] = event.changes

    timings = %{generation: generation, committed: committed, write_us: write_us}
    metrics = observe(engine, selection, query, expected, timings)
    report(Map.put(metrics, :operation, operation))
    receipt
  end

  defp observe(engine, selection, query, expected, timings) do
    status = await_generation(engine.index, timings.generation, now() + @change_timeout)
    ready = now()

    {read_us, %{source: :index} = indexed} =
      :timer.tc(fn -> check_page(engine, selection, query, expected) end)

    read_at = now()
    assert_parity(indexed, direct_page(engine, selection, query, expected))

    %{
      write_ms: milliseconds(timings.write_us),
      commit_to_ready_ms: ready - timings.committed,
      commit_to_first_indexed_read_ms: read_at - timings.committed,
      first_indexed_read_ms: milliseconds(read_us),
      ets_bytes: status.bytes,
      parity: true
    }
  end

  defp await_generation(key, original_generation, deadline) do
    case Index.status(key) do
      %{ready?: true, generation: generation} = status when generation != original_generation ->
        status

      _status ->
        if now() >= deadline, do: raise("projection generation did not advance")
        Process.sleep(@poll_interval_ms)
        await_generation(key, original_generation, deadline)
    end
  end

  defp compare_pages(engine, selection, query, expected) do
    %{source: :index} = indexed = check_page(engine, selection, query, expected)
    assert_parity(indexed, direct_page(engine, selection, query, expected))
  end

  defp direct_page(engine, selection, query, expected) do
    %{source: :storage} =
      check_page(engine, selection, Map.put(query, :source, :storage), expected)
  end

  defp assert_parity(indexed, direct) do
    true = indexed.entries == direct.entries
    true = indexed.quote_required == direct.quote_required
    :ok
  end

  defp check_page(engine, selection, query, expected) do
    {:ok, %{quote_required: [], next_cursor: nil} = page} =
      Reservo.search(engine, selection, query)

    assert_entries(page.entries, expected)
    page
  end

  defp assert_entries([], :empty), do: :ok

  defp assert_entries(
         [
           %{
             resource_id: @resource_id,
             rate_plan_id: @plan_id,
             total: %{amount: amount, currency: "EUR"},
             rate_plan_version: version
           }
         ],
         {amount, version}
       ),
       do: :ok

  defp assert_entries(entries, expected),
    do: raise("expected #{inspect(expected)}, got #{inspect(entries)}")

  defp report(value), do: IO.puts(inspect(value, pretty: true))
  defp now, do: System.monotonic_time(:millisecond)
  defp milliseconds(microseconds), do: Float.round(microseconds / 1_000, 3)
end

count =
  case System.argv() do
    [] -> 20_000
    [value] -> String.to_integer(value)
  end

Reservo.Bench.Projection.run(count)
