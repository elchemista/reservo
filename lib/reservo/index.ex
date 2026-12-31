defmodule Reservo.Index do
  @moduledoc """
  Optional, local ETS search projection. Start a child with the configured engine.

      engine = Reservo.new(repo: MyApp.Repo, index: [
        fields: ["type", "departure"], schedule: true,
        history_days: 0, horizon_months: 6, time_zone: "Europe/Rome"
      ])
      {Reservo.Index, engine: engine}

  Child options override engine index settings. By default attributes follow
  the allowed filter list or all fields. Per-resource schedule indexing is
  enabled by default. Unindexed predicates are still enforced.

  The default window starts at UTC midnight today and ends 400 days later.
  Set `:history_days` and one of `:horizon_days` or `:horizon_months`. Midnight
  follows the index `:time_zone`, while each resource keeps its local rules.
  `:active_only` skips inactive projections and `:cache_prices` prepares seasonal
  price bitmaps. Both default to true. A resource's `:maximum_advance_months`
  rule limits sales independently of the cache window.

  Tables are compressed and protected. A background refresh reads from storage in
  batches and atomically publishes the completed generation. Queries fall back to
  storage while the index warms up, when a known update is pending, or when the
  requested interval falls outside its coverage. Reads within a host transaction
  use the transaction's storage snapshot, including its own writes.
  """

  use GenServer
  require Logger

  alias Reservo.Engine
  alias Reservo.Index.{Generation, Retention}
  alias Reservo.Search.Reader
  alias Reservo.Storage.{Selector, Slice}

  @default_interval :timer.seconds(30)
  @default_max_age :timer.minutes(2)
  @batch_size 128
  @debounce 50
  @retry_delay :timer.seconds(1)

  @type key :: term()
  @type boot_option ::
          {:engine, Engine.t()}
          | {:name, key()}
          | {:fields, :all | [String.t()]}
          | {:schedule, boolean()}
          | {:interval, pos_integer()}
          | {:max_age, pos_integer()}
          | {:history_days, non_neg_integer()}
          | {:horizon_days, pos_integer()}
          | {:horizon_months, pos_integer()}
          | {:time_zone, String.t()}
          | {:active_only, boolean()}
          | {:cache_prices, boolean()}

  @doc "Starts a locally registered index. Use the same key as the engine's index option."
  @spec start_link([boot_option()]) :: GenServer.on_start()
  def start_link(opts) do
    engine = Keyword.fetch!(opts, :engine)
    key = Keyword.get(opts, :name, engine.index || engine.id)
    GenServer.start_link(__MODULE__, opts, name: server(key))
  end

  @doc false
  @spec child_spec([boot_option()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    engine = Keyword.fetch!(opts, :engine)
    key = Keyword.get(opts, :name, engine.index || engine.id)
    %{id: {__MODULE__, key}, start: {__MODULE__, :start_link, [opts]}, shutdown: 5_000}
  end

  @doc "Scans the inventory or joins an ongoing inventory scan. Waits for any targeted update first."
  @spec reload(key(), timeout()) :: :ok | {:error, atom()}
  def reload(key, timeout \\ :timer.seconds(60)),
    do: GenServer.call(server(key), :reload, timeout)

  @doc "Returns the active generation, coverage, readiness and refresh status."
  @spec status(key()) :: map()
  def status(key), do: GenServer.call(server(key), :status)

  @doc "Returns the metadata ETS table for an index running on this node."
  @spec reference(key()) :: :ets.tid() | nil
  def reference(nil), do: nil

  def reference(key) do
    case Registry.lookup(Reservo.Index.Registry, key) do
      [{_pid, {:table, table}}] -> table
      _ -> nil
    end
  end

  @doc false
  def read(%Engine{} = engine, window, query, initial, reduce) do
    table = reference(engine.index)

    with true <- belongs_to?(table, engine) and not Engine.in_transaction?(engine),
         {:ok, generation, checked_wall} <- ready(table, window, query) do
      fold(table, generation, checked_wall, window, query, initial, reduce)
    else
      false -> {:error, :index_unavailable}
      {:error, _} = error -> error
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    engine = Keyword.fetch!(opts, :engine)
    key = Keyword.get(opts, :name, engine.index || engine.id)
    opts = Keyword.merge(engine.index_options, opts)
    interval = positive_option!(opts, :interval, @default_interval)
    max_age = positive_option!(opts, :max_age, max(@default_max_age, interval * 2))
    retention = Retention.new!(opts)

    fields = %{
      attributes: index_fields(Keyword.get(opts, :fields, engine.allowed_filters || :all)),
      schedule: boolean_option!(opts, :schedule),
      active_only: boolean_option!(opts, :active_only),
      cache_prices: boolean_option!(opts, :cache_prices)
    }

    table =
      :ets.new(:reservo_index_metadata, [:set, :compressed, :protected, read_concurrency: true])

    :ets.insert(table, {:engine, identity(engine)})

    {{:table, ^table}, _old} =
      Registry.update_value(Reservo.Index.Registry, key, fn _old -> {:table, table} end)

    counter = :atomics.new(1, [])
    {:ok, _} = Registry.register(Reservo.Registry, {engine.id, :changes}, counter)

    state = %{
      counter: counter,
      received: 0,
      baseline: 0,
      engine: engine,
      table: table,
      active: nil,
      running: nil,
      pending: %{},
      interval: interval,
      max_age: max_age,
      retention: retention,
      fields: fields,
      waiters: [],
      timer: nil,
      last_full: nil
    }

    {:ok, state, {:continue, :initial_refresh}}
  end

  @impl true
  def handle_continue(:initial_refresh, state), do: {:noreply, start_refresh(state, :full)}

  @impl true
  def handle_call(:reload, from, state) do
    state = %{state | waiters: [from | state.waiters]}
    {:noreply, start_refresh(state, :full)}
  end

  def handle_call(:status, _from, state) do
    {generation, coverage} =
      case state.active do
        nil -> {nil, nil}
        active -> {active.id, active.coverage}
      end

    reply = %{
      generation: generation,
      fields: state.fields.attributes,
      schedule: state.fields.schedule,
      active_only: state.fields.active_only,
      cache_prices: state.fields.cache_prices,
      retention: state.retention,
      omitted_count: Generation.omitted_count(state.active),
      coverage: coverage,
      ready?: match?({:ok, _, _}, ready(state.table, coverage, nil)),
      refreshing?: not is_nil(state.running),
      resource_count: Generation.size(state.active),
      bytes: Generation.memory(state.active) + stage_memory(state.running)
    }

    {:reply, reply, state}
  end

  def handle_call(
        {:insert, token, projected},
        _from,
        %{running: %{token: token} = running} = state
      ) do
    {:reply, Generation.insert(running.stage, projected), state}
  end

  @impl true
  def handle_info({:refresh, token, mode}, %{timer: {_ref, token, mode}} = state) do
    {:noreply, start_refresh(%{state | timer: nil}, mode)}
  end

  def handle_info({:reservo_changes, ticket, %{changes: changes}}, state) do
    # Count deliveries, not the highest ticket. Different writers can send out of order.
    received = if ticket > state.baseline, do: state.received + 1, else: state.received
    pending = Enum.reduce(changes, state.pending, &remember_change(&1, &2, state.active))
    next = %{state | pending: pending, received: received}

    cond do
      map_size(pending) == 0 ->
        :ets.update_element(state.table, :snapshot, {7, received})
        {:noreply, next}

      state.running ->
        {:noreply, invalidate(next)}

      true ->
        {:noreply, next |> invalidate() |> schedule_changes()}
    end
  end

  def handle_info({:refresh_done, token, result}, %{running: %{token: token} = running} = state) do
    Process.demonitor(running.monitor, [:flush])
    {:noreply, finish_refresh(state, result)}
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{running: %{monitor: monitor}} = state
      ) do
    Logger.warning("Reservo index worker stopped (#{exit_kind(reason)})")
    {:noreply, finish_refresh(state, {:error, :unavailable})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{running: %{pid: pid}}), do: Process.exit(pid, :kill)
  def terminate(_reason, _state), do: :ok

  defp exit_kind(reason) when is_atom(reason), do: reason
  defp exit_kind(_reason), do: :unexpected_exit

  defp stage_memory(nil), do: 0
  defp stage_memory(%{stage: stage}), do: Generation.memory(stage)

  defp server(key), do: {:via, Registry, {Reservo.Index.Registry, key}}

  defp belongs_to?(nil, _engine), do: false

  defp belongs_to?(table, engine) do
    :ets.lookup(table, :engine) == [{:engine, identity(engine)}]
  rescue
    ArgumentError -> false
  end

  defp identity(engine) do
    {engine.id, engine.storage}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
  end

  defp ready(nil, _window, _query), do: {:error, :index_unavailable}

  defp ready(table, window, query) do
    case :ets.lookup(table, :snapshot) do
      [{:snapshot, generation, checked_at, checked_wall, max_age, counter, received}]
      when counter != nil ->
        if :atomics.get(counter, 1) == received and
             System.monotonic_time(:millisecond) - checked_at <= max_age and
             Generation.covers?(generation, window, query) do
          {:ok, generation, checked_wall}
        else
          {:error, :index_unavailable}
        end

      _ ->
        {:error, :index_unavailable}
    end
  rescue
    ArgumentError -> {:error, :index_unavailable}
  end

  defp fold(table, generation, checked_wall, window, query, initial, reduce) do
    result = Generation.fold(generation, query, initial, reduce)

    case ready(table, window, query) do
      {:ok, %{id: id}, _wall} when id == generation.id -> {:ok, result, checked_wall, id}
      _ -> {:error, :index_unavailable}
    end
  rescue
    exception in ArgumentError ->
      if Generation.alive?(generation),
        do: reraise(exception, __STACKTRACE__),
        else: {:error, :index_unavailable}
  end

  defp remember_change(%{resource_id: id, revision: incoming}, pending, active) do
    case Generation.revision(active, id) do
      {:ok, revision} when revision >= incoming -> pending
      _ -> Map.update(pending, id, incoming, &max(&1, incoming))
    end
  end

  defp invalidate(%{active: nil} = state), do: state

  defp invalidate(state) do
    :ets.update_element(state.table, :snapshot, {6, nil})
    state
  end

  # A full snapshot covers every commit signalled before it starts, including
  # a writer that exited between incrementing the counter and sending its ticket.
  defp reset_deliveries(state) do
    baseline = :atomics.get(state.counter, 1)
    state = if baseline != state.received, do: invalidate(state), else: state
    %{state | baseline: baseline, received: baseline}
  end

  defp start_refresh(%{running: running} = state, _mode) when not is_nil(running), do: state

  defp start_refresh(state, mode) do
    state = cancel_timer(state)
    owner = self()
    token = make_ref()
    target = Retention.coverage(state.retention, DateTime.utc_now())
    stage = Generation.new(target, state.fields)
    active = state.active
    required = state.pending

    full_checked_at = System.monotonic_time(:millisecond)
    full_checked_wall = DateTime.utc_now()

    mode =
      if mode == :changes and active != nil and active.coverage == target and
           map_size(required) > 0 and not reconciliation_due?(state, full_checked_at) do
        :changes
      else
        :full
      end

    state = if mode == :full, do: reset_deliveries(state), else: state

    {checked_at, checked_wall} =
      if mode == :full, do: {full_checked_at, full_checked_wall}, else: state.last_full

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          result =
            :telemetry.span([:reservo, :index, :refresh], %{mode: mode}, fn ->
              result =
                refresh(
                  state.engine,
                  {owner, stage.fields},
                  token,
                  mode,
                  stage.coverage,
                  active,
                  required
                )

              {result, %{mode: mode, result: elem(result, 0), pending: map_size(required)}}
            end)

          send(owner, {:refresh_done, token, result})
        end,
        [:link, :monitor]
      )

    %{
      state
      | running: %{
          token: token,
          pid: pid,
          monitor: monitor,
          stage: stage,
          checked_at: checked_at,
          checked_wall: checked_wall,
          mode: mode
        }
    }
  end

  defp refresh(%Engine{storage: {adapter, store}}, owner, token, mode, coverage, active, required) do
    slice = %Slice{window: coverage, selection: :all}

    adapter.snapshot(store, fn reader ->
      case mode do
        :changes ->
          update_changed(adapter, reader, slice, owner, token, required)

        :full ->
          reconcile(adapter, reader, slice, owner, token, active)
      end
    end)
  end

  defp update_changed(adapter, reader, slice, owner, token, required) do
    with :ok <- load_changes(adapter, reader, slice, owner, token, Map.keys(required), required) do
      {:ok, :patched}
    end
  end

  defp load_changes(adapter, reader, slice, owner, token, ids, required) do
    ids
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case load_changed_batch(adapter, reader, slice, owner, token, batch, required) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp load_changed_batch(adapter, reader, slice, owner, token, batch, required) do
    with {:ok, bundles} <- adapter.load(reader, batch, slice),
         revisions = Map.new(bundles, &{&1.resource.id, &1.resource.revision}),
         true <- revisions_cover?(batch, required, revisions) do
      insert_bundles(owner, token, bundles, slice.window)
    else
      false -> {:error, :stale_revision}
      {:error, _} = error -> error
    end
  end

  defp revisions_cover?(batch, required, revisions) do
    map_size(revisions) == length(batch) and
      Enum.all?(batch, fn id ->
        case Map.fetch(revisions, id) do
          {:ok, revision} -> revision >= Map.fetch!(required, id)
          :error -> false
        end
      end)
  end

  defp reconcile(adapter, reader, slice, owner, token, active) do
    comparable = active && active.coverage == slice.window
    old = if comparable, do: Generation.revisions(active), else: %{}

    with {:ok, batches} <-
           Reader.scan(adapter, reader, %Selector{mode: :inventory}, [], &prepend_batch/2) do
      case comparable && small_delta(batches, old) do
        [] ->
          {:ok, :unchanged}

        rows when is_list(rows) ->
          patch_rows(adapter, reader, slice, owner, token, rows)

        _ ->
          save_batches(adapter, reader, slice, owner, token, active, old, batches)
      end
    end
  end

  defp patch_rows(adapter, reader, slice, owner, token, rows) do
    with :ok <- load_changed(adapter, reader, slice, owner, token, rows), do: {:ok, :patched}
  end

  defp prepend_batch(rows, batches), do: {:cont, [rows | batches]}

  # Small reconciliations reuse the active tables. A deletion, a new horizon
  # or a large change requires building and swapping a complete generation.
  defp small_delta(batches, old) do
    changed = for rows <- batches, row <- rows, not same_revision?(row, old), do: row
    size = Enum.sum_by(batches, &length/1)

    if length(changed) <= @batch_size and
         size == map_size(old) + Enum.count(changed, fn {id, _} -> not Map.has_key?(old, id) end) do
      changed
    end
  end

  defp save_batches(adapter, reader, slice, owner, token, active, old, batches) do
    Enum.reduce_while(batches, {:ok, :updated}, fn rows, acc ->
      {unchanged, changed} = Enum.split_with(rows, &same_revision?(&1, old))

      case load_changed(adapter, reader, slice, owner, token, changed) do
        :ok ->
          copy_projections(unchanged, active, owner, token)
          {:cont, acc}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp same_revision?({id, revision}, revisions), do: Map.get(revisions, id) == revision

  defp load_changed(_adapter, _reader, _slice, _owner, _token, []), do: :ok

  defp load_changed(adapter, reader, slice, owner, token, rows) do
    with {:ok, bundles} <- Reader.load(adapter, reader, rows, slice) do
      insert_bundles(owner, token, bundles, slice.window)
    end
  end

  defp copy_projections([], _active, _owner, _token), do: :ok

  defp copy_projections(rows, active, {owner, _fields}, token) do
    projected =
      Enum.map(rows, fn {id, revision} ->
        {:ok, ^revision, projection} = Generation.fetch(active, id)
        projection
      end)

    GenServer.call(owner, {:insert, token, projected}, :infinity)
  end

  defp insert_bundles({owner, fields}, token, bundles, coverage) do
    projected = Enum.map(bundles, &Generation.project(&1, coverage, fields))
    GenServer.call(owner, {:insert, token, projected}, :infinity)
  end

  defp finish_refresh(state, {:ok, change}) do
    running = state.running
    # Do not let a concurrent fold accept a partially applied batch.
    if change == :patched, do: invalidate(state)
    {active, retired} = updated_generation(state.active, running.stage, change)
    pending = missing_revisions(state.pending, active)
    next = %{state | active: active, pending: pending, last_full: last_full_refresh(state)}

    publish(next)
    Generation.delete(retired)

    if running.mode == :changes and next.waiters != [] do
      start_refresh(%{next | running: nil}, :full)
    else
      next
      |> reply_to_waiters(:ok)
      |> schedule_after_success()
    end
  end

  defp finish_refresh(state, {:error, reason} = error) do
    Generation.delete(state.running.stage)
    delay = retry_delay(state, reason)

    state
    |> reply_to_waiters(error)
    |> schedule(:full, delay)
  end

  defp updated_generation(active, stage, :updated), do: {stage, active}
  defp updated_generation(active, stage, :unchanged), do: {active, stage}

  defp updated_generation(active, stage, :patched) do
    {Generation.apply_changes(active, stage), stage}
  end

  defp publish(state) do
    running = state.running

    :ets.insert(state.table, {
      :snapshot,
      state.active,
      running.checked_at,
      running.checked_wall,
      state.max_age,
      if(state.pending == %{}, do: state.counter),
      state.received
    })
  end

  defp last_full_refresh(%{running: %{mode: :full} = running}),
    do: {running.checked_at, running.checked_wall}

  defp last_full_refresh(state), do: state.last_full

  defp reply_to_waiters(state, reply) do
    Enum.each(state.waiters, &GenServer.reply(&1, reply))
    %{state | running: nil, waiters: []}
  end

  defp schedule_after_success(%{pending: pending} = state) when map_size(pending) == 0,
    do: schedule_reconciliation(state)

  defp schedule_after_success(state), do: schedule(state, :changes, @debounce)

  defp retry_delay(%{running: %{mode: :changes}}, :stale_revision), do: @retry_delay
  defp retry_delay(state, _reason), do: state.interval

  defp missing_revisions(pending, active) do
    Map.reject(pending, fn {id, wanted} ->
      case Generation.revision(active, id) do
        {:ok, revision} -> revision >= wanted
        :missing -> false
      end
    end)
  end

  defp reconciliation_due?(%{last_full: nil}, _now), do: true
  defp reconciliation_due?(state, now), do: now - elem(state.last_full, 0) >= state.interval

  defp schedule_changes(%{timer: {_ref, _token, :changes}} = state), do: state
  defp schedule_changes(state), do: schedule(state, :changes, @debounce)

  defp schedule_reconciliation(state) do
    elapsed = System.monotonic_time(:millisecond) - elem(state.last_full, 0)
    rollover = Retention.rollover_ms(state.retention, DateTime.utc_now(), state.active.coverage)
    schedule(state, :full, min(rollover, max(state.interval - elapsed, 0)))
  end

  defp schedule(state, mode, delay) do
    state = cancel_timer(state)
    token = make_ref()
    timer = Process.send_after(self(), {:refresh, token, mode}, delay)
    %{state | timer: {timer, token, mode}}
  end

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: {timer, _token, _mode}} = state) do
    Process.cancel_timer(timer)
    %{state | timer: nil}
  end

  defp index_fields(:all), do: :all

  defp index_fields(fields) do
    if is_list(fields) and Enum.all?(fields, &(is_binary(&1) and &1 != "")),
      do: MapSet.new(fields),
      else: raise(ArgumentError, "fields must be :all or a list of non-empty strings")
  end

  defp boolean_option!(opts, field) do
    case Keyword.get(opts, field, true) do
      value when is_boolean(value) -> value
      _ -> raise ArgumentError, "expected a boolean for #{inspect(field)}"
    end
  end

  defp positive_option!(opts, field, default) do
    case Keyword.get(opts, field, default) do
      value when is_integer(value) and value > 0 -> value
      _ -> raise ArgumentError, "expected a positive integer for #{inspect(field)}"
    end
  end
end
