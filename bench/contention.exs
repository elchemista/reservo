Code.require_file("support.exs", __DIR__)

defmodule Reservo.Bench.Contention do
  alias Reservo.Bench.{Repo, Support}
  alias Reservo.Storage.Postgres.Payload
  alias Reservo.Storage.Receipt

  @caller "contention-benchmark"
  @now ~U[2032-01-01 10:00:00Z]
  @start ~U[2032-06-01 10:00:00Z]
  @wait :timer.minutes(2)

  def run do
    config = %{
      resources: env_integer("RESERVO_CONTENTION_RESOURCES", 20_000),
      engines: env_integer("RESERVO_CONTENTION_ENGINES", 1),
      workers: env_integer("RESERVO_CONTENTION_WORKERS", 16),
      waves: env_integer("RESERVO_CONTENTION_WAVES", 20),
      pool_size: env_integer("RESERVO_CONTENTION_POOL_SIZE", 16)
    }

    required = (config.workers + 3) * config.waves

    unless config.workers >= 2 and config.resources >= required do
      raise ArgumentError, "contention needs at least two workers and #{required} resources"
    end

    {:ok, _repo} = Support.start_repo(pool_size: config.pool_size)

    Support.with_inventory(config.resources, [index: false], fn engine, prefix ->
      report("Environment", Map.merge(config, Support.environment()))

      for scenario <- [:independent, :overlap, :same_command, :adjacent] do
        measure_case(engine, prefix, config, scenario)
      end
    end)
  end

  defp measure_case(engine, prefix, config, scenario) do
    requests =
      for wave <- 0..(config.waves - 1) do
        for worker <- 0..(config.workers - 1), do: request(config, scenario, wave, worker)
      end

    waves = Enum.map(requests, &race(engine, config.engines, &1))
    Enum.each(waves, &verify_wave!(&1, scenario, config.workers))
    samples = Enum.flat_map(waves, fn {_wall, results} -> results end)
    outcomes = outcomes(samples)

    resources = requests |> List.flatten() |> Enum.map(& &1.resource_id) |> Enum.uniq()
    receipts = for {_, {:ok, receipt}} <- samples, do: receipt
    persisted = verify_persistence!(prefix, resources, receipts)
    waves_us = Enum.map(waves, &elem(&1, 0))

    report(
      "Contention result",
      %{
        scenario: scenario,
        outcomes: outcomes,
        request_latency_ms: percentiles(Enum.map(samples, &elem(&1, 0))),
        wave_latency_ms: percentiles(waves_us),
        requests_per_second: Float.round(length(samples) * 1_000_000 / Enum.sum(waves_us), 1),
        persisted: persisted
      }
    )
  end

  defp request(config, scenario, wave, worker) do
    resource = resource_number(config, scenario, wave, worker)
    offset = if scenario == :adjacent, do: worker * 3_600, else: 0
    command = if scenario == :same_command, do: wave, else: wave * config.workers + worker
    from = DateTime.add(@start, offset)

    %{
      resource_id: Integer.to_string(resource),
      rate_plan_id: "standard",
      party_size: 1,
      caller_id: @caller <> "-" <> Atom.to_string(scenario),
      command_id: Integer.to_string(command),
      now: @now,
      window: %{from: from, to: DateTime.add(from, 3_600)}
    }
  end

  defp resource_number(config, :independent, wave, worker),
    do: wave * config.workers + worker + 1

  defp resource_number(config, scenario, wave, _worker) do
    offset =
      case scenario do
        :overlap -> 0
        :same_command -> config.waves
        :adjacent -> 2 * config.waves
      end

    config.waves * config.workers + offset + wave + 1
  end

  defp race(engine, engine_count, requests) do
    parent = self()
    gate = make_ref()

    # Independent engine IDs share the database and pool but have separate retry queues.
    tasks =
      Enum.with_index(requests, fn request, worker ->
        id = {engine.id, rem(worker, engine_count)}
        start_client(%{engine | id: id}, request, parent, gate)
      end)

    Enum.each(tasks, &wait_ready(&1.pid, gate))

    :timer.tc(fn ->
      Enum.each(tasks, &send(&1.pid, {:start, gate}))
      Task.await_many(tasks, @wait)
    end)
  end

  defp start_client(engine, request, parent, gate) do
    Task.async(fn ->
      send(parent, {:ready, gate, self()})

      receive do
        {:start, ^gate} -> :timer.tc(fn -> Reservo.confirm(engine, request) end)
      after
        @wait -> raise "contention start barrier timed out"
      end
    end)
  end

  defp wait_ready(pid, gate) do
    receive do
      {:ready, ^gate, ^pid} -> :ok
    after
      @wait -> raise "contention clients did not reach the barrier"
    end
  end

  defp status({:ok, %Receipt{replayed?: true}}), do: :replayed
  defp status({:ok, %Receipt{replayed?: false}}), do: :confirmed
  defp status({:error, reason}), do: reason

  defp outcomes(samples) do
    Enum.frequencies_by(samples, fn {_latency, outcome} -> status(outcome) end)
  end

  defp verify_wave!({_wall, results}, scenario, clients) do
    outcomes = outcomes(results)

    valid? =
      case scenario do
        :independent -> outcomes == %{confirmed: clients}
        :overlap -> outcomes == %{confirmed: 1, slot_taken: clients - 1}
        :same_command -> outcomes == %{confirmed: 1, replayed: clients - 1}
        :adjacent -> outcomes == %{confirmed: clients}
      end

    unless valid?, do: raise("unexpected #{scenario} outcomes: #{inspect(outcomes)}")
  end

  defp verify_persistence!(prefix, resources, receipts) do
    by_command = Enum.group_by(receipts, &{&1.caller_id, &1.command_id})
    Enum.each(by_command, &verify_replays!/1)

    expected_ids = MapSet.new(receipts, & &1.result.id)

    bookings =
      Repo.query!(
        "SELECT id, version FROM #{prefix}.reservo_bookings WHERE resource_id = ANY($1::text[])",
        [resources]
      ).rows

    allocations =
      Repo.query!(
        """
        SELECT booking_id, released_at FROM #{prefix}.reservo_allocations
        WHERE resource_id = ANY($1::text[])
        """,
        [resources]
      ).rows

    true = MapSet.new(bookings, fn [id, 1] -> id end) == expected_ids
    true = MapSet.new(allocations, fn [id, nil] -> id end) == expected_ids
    true = length(bookings) == length(allocations) and length(bookings) == map_size(by_command)

    verify_revisions!(prefix, resources)
    verify_receipts!(prefix, receipts, by_command)

    %{
      bookings: length(bookings),
      active_allocations: length(allocations),
      receipts: map_size(by_command)
    }
  end

  defp verify_replays!({_command, outcomes}) do
    [receipt] = Enum.uniq_by(outcomes, &{&1.result, &1.events, &1.revisions, &1.fingerprint})
    [%{booking_id: booking_id, type: :booking_confirmed}] = receipt.events
    true = booking_id == receipt.result.id
    [_created] = Enum.reject(outcomes, & &1.replayed?)
  end

  defp verify_revisions!(prefix, resources) do
    %{rows: [[0]]} =
      Repo.query!(
        """
        SELECT COUNT(*) FROM #{prefix}.reservo_resources r
        LEFT JOIN (
          SELECT resource_id, COUNT(*) AS count
          FROM #{prefix}.reservo_allocations
          WHERE resource_id = ANY($1::text[])
          GROUP BY resource_id
        ) a ON a.resource_id = r.id
        WHERE r.id = ANY($1::text[]) AND r.revision != 2 + COALESCE(a.count, 0)
        """,
        [resources]
      )
  end

  defp verify_receipts!(prefix, [first | _], by_command) do
    rows =
      Repo.query!(
        "SELECT command_id, receipt FROM #{prefix}.reservo_commands WHERE caller_id = $1",
        [first.caller_id]
      ).rows

    actual = MapSet.new(rows, &verify_stored_receipt!(&1, first.caller_id, by_command))
    true = actual == MapSet.new(Map.keys(by_command))
  end

  defp verify_stored_receipt!([id, data], caller_id, by_command) do
    key = {caller_id, id}
    expected = by_command |> Map.fetch!(key) |> Enum.find(&(not &1.replayed?))
    {:ok, ^expected} = Payload.decode(data, Receipt)
    key
  end

  defp percentiles(values) do
    sorted = Enum.sort(values)

    Map.new([50, 95, 99], fn percentile ->
      rank = div(length(sorted) * percentile + 99, 100) - 1
      {percentile, Float.round(Enum.at(sorted, rank) / 1_000, 3)}
    end)
  end

  defp env_integer(name, default) do
    case Integer.parse(System.get_env(name, Integer.to_string(default))) do
      {value, ""} when value > 0 -> value
      _ -> raise ArgumentError, "#{name} must be a positive integer"
    end
  end

  defp report(label, result), do: IO.puts(label <> ": " <> inspect(result, pretty: true))
end

Reservo.Bench.Contention.run()
