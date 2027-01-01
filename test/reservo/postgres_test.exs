Code.require_file("../../examples/host_transaction.exs", __DIR__)
Code.require_file("../support/postgres_repo_helper.exs", __DIR__)

defmodule Reservo.PostgresTest do
  use ExUnit.Case, async: false

  alias Reservo.Examples.HostTransaction
  alias Reservo.PostgresTest.Repo
  alias Reservo.Resource.Input
  alias Reservo.Storage.{ChangeSet, Page, Postgres, Receipt, Selector, Slice}
  alias Reservo.Storage.Postgres.{Names, Payload}

  @database_url System.get_env("RESERVO_TEST_DATABASE_URL")
  if is_nil(@database_url),
    do: @moduletag(skip: "set RESERVO_TEST_DATABASE_URL to run PostgreSQL integration tests")

  @now ~U[2032-01-01 10:00:00Z]
  @window %{from: ~U[2032-06-01 10:00:00Z], to: ~U[2032-06-01 13:00:00Z]}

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
    schema = "reservo_test_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    {:ok, supervisor} = Repo.start_link(url: @database_url, log: false, pool_size: 6)
    Process.unlink(supervisor)

    on_exit(fn ->
      Repo.query!("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      Supervisor.stop(supervisor)
    end)

    Repo.query!("CREATE SCHEMA #{schema}")
    :ok = Ecto.Migrator.up(Repo, 1, Migration, prefix: schema, log: false)

    {:ok, schema: schema, engine: Reservo.new(repo: Repo, prefix: schema)}
  end

  use Reservo.Storage.ContractTest, adapter: Postgres

  test "search uses authorized pairs, filter values and the latest tariff", %{engine: engine} do
    register(engine, "search-a", "primary")
    register(engine, "search-b", "secondary")

    assert {:ok, %{result: %{version: 2}}} =
             Reservo.put_rate_plan(engine, "search-a", "primary", %{
               currency: "EUR",
               amount: 15_000,
               attributes: %{"kind" => "coupe"}
             })

    query = %{
      window: @window,
      party_size: 8,
      now: @now,
      source: :storage,
      filters: %{"kind" => {:in, ["coupe"]}, "capacity_group" => {:gte, 8}}
    }

    assert {:ok, %{entries: [%{resource_id: "search-a", rate_plan_version: 2}]}} =
             Reservo.search(engine, [{"search-a", "primary"}], query)

    assert {:ok, %{entries: []}} =
             Reservo.search(engine, [{"search-a", "secondary"}, {"search-b", "primary"}], query)
  end

  test "pricing skips calendar reads and calendar operations skip tariff reads", %{engine: engine} do
    register(engine, "lean-reads", "primary")
    handler = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.observe_query/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _} =
             Reservo.put_rate_plan(engine, "lean-reads", "primary", %{
               currency: "EUR",
               amount: 25_000
             })

    assert_receive :read_rates, 0
    refute_receive :read_allocations, 0

    assert {:ok, _} = Reservo.availability(engine, "lean-reads", @window, now: @now)
    assert_receive :read_allocations, 0
    refute_receive :read_rates, 0
  end

  def observe_query(_event, _metrics, %{query: "SELECT " <> sql}, caller) when caller == self() do
    if sql =~ "reservo_allocations", do: send(caller, :read_allocations)
    if sql =~ "reservo_rate_plans", do: send(caller, :read_rates)
    :ok
  end

  def observe_query(_, _, _, _), do: :ok

  test "inventory cursors stop at the snapshot boundary", %{engine: engine, schema: schema} do
    register(engine, "scan-a", "primary")
    register(engine, "scan-b", "primary")

    {:ok, {reader, cursor}} =
      Postgres.snapshot([repo: Repo, prefix: schema], fn reader ->
        selector = %Selector{mode: :inventory}

        assert {:ok, %{entries: [{first_id, revision}], cursor: cursor}} =
                 Postgres.scan(reader, selector, %Page{limit: 1})

        assert is_integer(revision)
        assert cursor

        assert {:error, :invalid_cursor} =
                 Postgres.scan(reader, %Selector{mode: :search}, %Page{limit: 1, cursor: cursor})

        assert {:ok, %{entries: [{next_id, _}]}} =
                 Postgres.scan(reader, selector, %Page{limit: 1, cursor: cursor})

        assert next_id > first_id
        {:ok, {reader, cursor}}
      end)

    assert {:error, :invalid_cursor} =
             Postgres.snapshot([repo: Repo, prefix: schema], fn fresh ->
               Postgres.scan(fresh, %Selector{mode: :inventory}, %Page{limit: 1, cursor: cursor})
             end)

    assert {:error, :snapshot_expired} = Postgres.fetch(reader, {:resource, "scan-a"})
  end

  test "empty or malformed selections never widen the set of authorized resources", %{
    engine: engine,
    schema: schema
  } do
    register(engine, "restricted", "primary")
    {:ok, _} = Reservo.confirm(engine, booking("restricted", "restricted-booking"))
    opts = [repo: Repo, prefix: schema]

    assert {:ok, :checked} =
             Postgres.snapshot(opts, fn reader ->
               assert {:ok, %{entries: [], cursor: nil}} =
                        Postgres.scan(reader, %Selector{selection: []}, %Page{})

               for selection <- [:invalid, ["restricted"], [{"restricted", nil}]] do
                 assert {:error, :invalid_query} =
                          Postgres.scan(reader, %Selector{selection: selection}, %Page{})
               end

               assert {:error, :invalid_query} =
                        Postgres.scan(reader, %Selector{}, %Page{limit: 0})

               assert {:ok, []} = Postgres.load(reader, [], %Slice{})

               assert {:error, :not_found} =
                        Postgres.load(reader, ["restricted", "missing"], %Slice{})

               assert {:ok, [%{allocations: [_], rate_plans: []}]} =
                        Postgres.load(reader, ["restricted"], %Slice{selection: []})

               {:ok, :checked}
             end)
  end

  test "corrupt payloads fail both point and batch reads without returning partial data", %{
    engine: engine,
    schema: schema
  } do
    register(engine, "intact", "primary")
    register(engine, "broken", "primary")
    {:ok, resource} = Reservo.get_resource(engine, "broken")
    corrupt = [<<131, 255>>, Payload.encode(%{}), Payload.encode(resource) <> "trailing"]

    assert {:error, :undo} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")

               for payload <- corrupt do
                 Repo.query!(
                   "UPDATE #{schema}.reservo_resources SET payload = $1 WHERE id = $2",
                   [payload, "broken"]
                 )

                 assert {:error, :unavailable} = Reservo.get_resource(engine, "broken")

                 assert {:error, :unavailable} =
                          Postgres.snapshot([repo: Repo, prefix: schema], fn reader ->
                            Postgres.load(reader, ["intact", "broken"], %Slice{})
                          end)
               end

               {:error, :undo}
             end)

    assert {:ok, ^resource} = Reservo.get_resource(engine, "broken")
  end

  test "a host transaction needs snapshot isolation and survives a failed read", %{
    engine: engine,
    schema: schema
  } do
    assert {:ok, :checked} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
               assert {:error, :snapshot_isolation} = Reservo.get_resource(engine, "missing")
               {:ok, :checked}
             end)

    assert {:ok, :checked} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")

               assert {:error, :unavailable} =
                        Postgres.snapshot([repo: Repo, prefix: schema], fn _ ->
                          Repo.query!("SELECT 1 / 0")
                        end)

               assert [[1]] = Repo.query!("SELECT 1").rows
               {:ok, :checked}
             end)
  end

  test "rolling back a migration affects only the selected schema", %{schema: schema, engine: e} do
    other = schema <> "_other"
    Repo.query!("CREATE SCHEMA #{other}")
    on_exit(fn -> Repo.query!("DROP SCHEMA IF EXISTS #{other} CASCADE") end)
    :ok = Ecto.Migrator.up(Repo, 1, Migration, prefix: other, log: false)
    isolated = Reservo.new(repo: Repo, prefix: other)
    register(isolated, "isolated", "primary")
    register(e, "original", "primary")
    :ok = Ecto.Migrator.down(Repo, 1, Migration, prefix: other, log: false)
    assert {:error, :migration_required} = Reservo.get_resource(isolated, "isolated")
    assert {:ok, _} = Reservo.get_resource(e, "original")
  end

  test "schema names preserve embedded quotes and reject truncation or invalid bytes" do
    assert Names.table(~s(my"schema), :bookings) == ~s("my""schema"."reservo_bookings")

    for prefix <- ["", String.duplicate("x", 64), <<255>>, "tenant" <> <<0>>] do
      assert_raise ArgumentError, fn -> Names.table(prefix, :bookings) end
    end
  end

  @tag :distributed
  if not Node.alive?() or not :net_kernel.longnames(),
    do: @tag(skip: "run with elixir --name reservo_test@127.0.0.1 -S mix test")

  test "disconnected BEAM nodes cannot commit competing bookings from the same revision", %{
    engine: engine
  } do
    peer = Reservo.TestPeer.start()
    repo_file = Path.expand("../support/postgres_repo_helper.exs", __DIR__)
    :peer.call(peer, Code, :require_file, [repo_file])
    repo = {Repo, url: @database_url, log: false, pool_size: 2}
    {:ok, _} = :peer.call(peer, Supervisor, :start_child, [Reservo.Supervisor, repo])
    assert [] = :peer.call(peer, Node, :list, [])

    register(engine, "partition", "primary")
    local = booking("partition", "local")
    remote = booking("partition", "remote")

    # Pin a stale snapshot on this node, then commit on the isolated VM.
    assert {:error, :transaction_retry} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
               assert {:ok, %{revision: 2}} = Reservo.get_resource(engine, "partition")

               assert {:ok, %{replayed?: false}} =
                        :peer.call(peer, Reservo, :confirm, [engine, remote])

               assert {:ok, %{revision: 2}} = Reservo.get_resource(engine, "partition")
               Reservo.confirm(engine, local)
             end)

    assert {:error, :slot_taken} = Reservo.confirm(engine, local)
    assert {:error, :not_found} = Reservo.get_receipt(engine, "operator", "local")
    assert {:ok, %{replayed?: true, result: winner}} = Reservo.confirm(engine, remote)
    assert {:ok, [^winner]} = Reservo.list_bookings(engine, "partition", @window)
    assert {:ok, %{revision: 3}} = Reservo.get_resource(engine, "partition")
    assert [] = :peer.call(peer, Node, :list, [])
  end

  test "a rollback removes the allocation and receipt without dispatching", %{engine: engine} do
    register(engine, "rollback", "primary")
    :ok = Reservo.subscribe(engine, {:resource, "rollback"})

    assert {:error, :rollback_probe} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
               assert {:ok, receipt} = Reservo.confirm(engine, booking("rollback", "probe"))
               assert {:error, :uncommitted_event} = Reservo.dispatch(engine, hd(receipt.events))
               {:error, :rollback_probe}
             end)

    assert {:error, :not_found} = Reservo.get_receipt(engine, "operator", "probe")
    refute_receive {:reservo, _, {:resource, "rollback"}, _}, 25
    assert {:ok, _} = Reservo.confirm(engine, booking("rollback", "probe"))
  end

  test "the host writes one durable owner notice per event in the booking transaction", %{
    engine: engine,
    schema: schema
  } do
    table = schema <> ".owner_notices"
    Repo.query!("CREATE TABLE #{table} (event_id text PRIMARY KEY, resource_id text NOT NULL)")
    register(engine, "stella", "primary")

    args = booking("stella", "owner-notice")
    authorize = fn -> :ok end

    enqueue = fn event ->
      [change] = event.changes

      Repo.query!(
        "INSERT INTO #{table} (event_id, resource_id) VALUES ($1, $2)",
        [event.id, change.resource_id]
      )

      :ok
    end

    assert {:error, :notice_write_failed} =
             HostTransaction.confirm(
               Repo,
               engine,
               args,
               authorize,
               fn event ->
                 :ok = enqueue.(event)
                 {:error, :notice_write_failed}
               end
             )

    assert Repo.query!("SELECT event_id FROM #{table}").rows == []
    assert {:ok, receipt} = HostTransaction.confirm(Repo, engine, args, authorize, enqueue)

    assert {:ok, %{replayed?: true}} =
             HostTransaction.confirm(Repo, engine, args, authorize, enqueue)

    assert [%{id: event_id}] = receipt.events

    assert Repo.query!("SELECT event_id, resource_id FROM #{table}").rows == [
             [event_id, "stella"]
           ]
  end

  test "competing reservations serialize and retries replay the original event", %{engine: engine} do
    register(engine, "race", "primary")

    results = confirm_concurrently(engine, [booking("race", "race-a"), booking("race", "race-b")])

    assert [{:ok, receipt}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert [{:error, :slot_taken}] = Enum.filter(results, &match?({:error, _}, &1))

    assert {:ok, %{replayed?: true, events: events}} =
             Reservo.confirm(engine, booking("race", receipt.command_id))

    assert events == receipt.events

    assert {:ok, %{result: %{status: :cancelled}}} =
             Reservo.cancel(engine, receipt.result.id, 1, command_id: "race-cancel", now: @now)

    assert {:ok, _} = Reservo.confirm(engine, booking("race", "race-replacement"))
  end

  test "simultaneous attempts with the same command persist a single booking and event", %{
    engine: engine
  } do
    register(engine, "replay-race", "primary")
    args = booking("replay-race", "concurrent-replay")

    receipts =
      engine
      |> confirm_concurrently(List.duplicate(args, 4))
      |> Enum.map(fn {:ok, receipt} -> receipt end)

    assert [original] = Enum.reject(receipts, & &1.replayed?)

    assert Enum.all?(receipts, fn receipt ->
             receipt.result == original.result and receipt.events == original.events
           end)

    assert {:ok, %{revision: 3, occupied: [_]}} =
             Reservo.calendar(engine, "replay-race", @window)

    assert {:ok, ^original} = Reservo.get_receipt(engine, "operator", "concurrent-replay")
  end

  test "eight concurrent requests persist adjacent half-open intervals on one resource", %{
    engine: engine
  } do
    register(engine, "adjacent", "primary", %{})

    requests =
      for half_hour <- 0..7 do
        from = DateTime.add(@window.from, half_hour * 1_800)
        window = %{from: from, to: DateTime.add(from, 1_800)}
        %{booking("adjacent", "adjacent-#{half_hour}") | window: window}
      end

    results = confirm_concurrently(engine, requests)
    assert Enum.all?(results, &match?({:ok, %Receipt{replayed?: false}}, &1))

    horizon = %{from: @window.from, to: DateTime.add(@window.from, 8 * 1_800)}

    assert {:ok, %{revision: 10, occupied: occupied}} =
             Reservo.calendar(engine, "adjacent", horizon)

    assert Enum.map(occupied, &interval_in_seconds/1) ==
             Enum.map(requests, &interval_in_seconds(&1.window))
  end

  test "an exclusion violation rolls back a prior release within the host transaction", %{
    engine: engine,
    schema: schema
  } do
    resource_id = "exclusion"
    register(engine, resource_id, "primary")

    later = %{from: ~U[2032-06-01 14:00:00Z], to: ~U[2032-06-01 17:00:00Z]}

    assert {:ok, %{result: first}} = Reservo.block(engine, resource_id, @window, now: @now)

    assert {:ok, %{result: second, revisions: %{^resource_id => revision}}} =
             Reservo.block(engine, resource_id, later, now: @now)

    replacement = %{first | id: "replacement", window: second.window}

    receipt = %Receipt{
      caller_id: "operator",
      command_id: "exclusion-probe",
      fingerprint: "probe",
      result: replacement,
      events: [],
      revisions: %{resource_id => revision + 1}
    }

    changes = %ChangeSet{
      caller_id: receipt.caller_id,
      command_id: receipt.command_id,
      fingerprint: receipt.fingerprint,
      expected: %{resource_id => revision},
      operations: [{:release, %{first | released_at: @now}}, {:allocate, replacement}],
      receipt: receipt
    }

    assert {:ok, :transaction_remains_usable} =
             Repo.transact(fn ->
               Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")

               assert {:error, :slot_taken} =
                        Postgres.commit([repo: Repo, prefix: schema], changes)

               assert {:ok, %{revision: ^revision}} = Reservo.get_resource(engine, resource_id)
               {:ok, :transaction_remains_usable}
             end)

    assert {:error, :not_found} = Reservo.get_receipt(engine, "operator", "exclusion-probe")
    assert {:error, :slot_taken} = Reservo.block(engine, resource_id, @window, now: @now)
  end

  test "guest amendments preserve occupancy after a schedule change and withdrawal", %{engine: e} do
    register(e, "closed", "primary")
    assert {:ok, %{result: b}} = Reservo.confirm(e, booking("closed", "existing"))
    updated = %Input{capacity: 8, time_zone: "Europe/Rome", rules: %{check_in_time: ~T[15:00:00]}}
    assert {:ok, _} = Reservo.update_resource(e, "closed", 3, updated)
    assert {:ok, _} = Reservo.deactivate_resource(e, "closed", 4)
    assert {:error, :capacity_exceeded} = Reservo.reschedule(e, b.id, 1, %{party_size: 9})

    assert {:error, :price_changed} =
             Reservo.reschedule(e, b.id, 1, %{
               party_size: 7,
               expected_total: %{amount: 1, currency: "EUR"}
             })

    assert {:ok, %{result: amended}} = Reservo.reschedule(e, b.id, 1, %{party_size: 7})
    assert b.allocation_id == amended.allocation_id
    assert {:ok, [%{party_size: 7, version: 2}]} = Reservo.list_bookings(e, "closed", @window)
    assert {:ok, %{allocations: [allocation]}} = Reservo.calendar(e, "closed", @window)
    assert allocation.id == b.allocation_id
  end

  test "an operator can replace a resource only for the remaining rental", %{engine: e} do
    register(e, "origin", "primary")
    register(e, "replacement", "primary")
    assert {:ok, %{result: b}} = Reservo.confirm(e, booking("origin", "broken"))
    now = DateTime.add(@window.from, 3600)
    attrs = %{resource_id: "replacement", now: now}
    assert {:error, :insufficient_notice} = Reservo.reschedule(e, b.id, 1, attrs)
    move = Map.put(attrs, :operator_transfer, true)
    assert {:error, :invalid_transfer} = Reservo.reschedule(e, b.id, 1, %{move | now: @now})
    assert {:ok, _} = Reservo.block(e, "replacement", @window)
    assert {:ok, [block]} = Reservo.list_blocks(e, "replacement", @window)
    assert {:error, :slot_taken} = Reservo.reschedule(e, b.id, 1, move)
    assert {:ok, _} = Reservo.unblock(e, block.id)
    assert {:ok, _} = Reservo.block(e, "replacement", %{@window | to: now})
    assert {:ok, %{result: %{resource_id: "replacement"}}} = Reservo.reschedule(e, b.id, 1, move)
    assert {:ok, []} = Reservo.list_bookings(e, "origin", @window)
    assert {:ok, [_]} = Reservo.list_bookings(e, "replacement", @window)
    assert {:ok, %{allocations: [_, second]}} = Reservo.calendar(e, "replacement", @window)
    assert DateTime.compare(second.window.from, now) == :eq
  end

  test "a hold can be converted exactly once and audit columns are populated", %{
    engine: e,
    schema: schema
  } do
    register(e, "reserved", "primary")

    attrs =
      Map.put(booking("reserved", "hold"), :expires_at, DateTime.add(DateTime.utc_now(), 300))

    assert {:ok, %{result: %{status: :held} = hold, events: [event]}} = Reservo.hold(e, attrs)
    assert {:error, :slot_taken} = Reservo.confirm(e, booking("reserved", "duplicate"))
    opts = [caller_id: "operator", command_id: "accept"]

    assert {:ok, %{result: %{status: :confirmed, version: 2}}} =
             Reservo.confirm_hold(e, hold.id, 1, opts)

    assert {:ok, %{replayed?: true}} = Reservo.confirm_hold(e, hold.id, 1, opts)

    assert {:error, :unsupported_event_version} =
             Reservo.dispatch(e, %{event | schema_version: 99})

    assert {:error, :invalid_id} = Reservo.get_booking(e, 123)

    assert {:error, :already_exists} =
             Reservo.register_resource(e, %Input{capacity: 1, time_zone: "Etc/UTC"},
               id: "reserved"
             )

    for table <- ~w(bookings commands) do
      assert [[true]] ==
               Repo.query!(
                 "SELECT bool_and(inserted_at IS NOT NULL) FROM #{schema}.reservo_#{table}"
               ).rows
    end
  end

  test "an expired hold releases the exclusion constraint on the next write", %{engine: e} do
    register(e, "expiring", "primary")
    expiry = DateTime.add(DateTime.utc_now(), 400, :millisecond)

    assert {:ok, %{result: hold}} =
             Reservo.hold(e, Map.put(booking("expiring", "expires"), :expires_at, expiry))

    Process.sleep(max(0, DateTime.diff(expiry, DateTime.utc_now(), :millisecond) + 5))
    assert {:ok, %{status: :expired}} = Reservo.get_booking(e, hold.id)
    assert {:error, :hold_expired} = Reservo.confirm_hold(e, hold.id, 1)
    assert {:ok, %{occupied: []}} = Reservo.calendar(e, "expiring", @window)
    assert {:ok, _} = Reservo.confirm(e, booking("expiring", "available"))
  end

  test "typed filters, derived extras and distinct facets agree in SQL and ETS", %{engine: e} do
    engine = %{e | index: e.id}
    day = Date.add(Date.utc_today(), 10)
    dates = %{from: day, to: Date.add(day, 1)}

    for {id, group} <- [{"a-boat", "included"}, {"b-boat", "included"}, {"c-boat", "excluded"}] do
      res = %Input{
        capacity: 8,
        time_zone: "Etc/UTC",
        attributes: %{
          "group" => group,
          "type" => "catamaran",
          "length" => 13.5,
          "equipment" => ["gps", "wifi"]
        }
      }

      assert {:ok, _} = Reservo.register_resource(engine, res, id: id)

      for {key, amount, extras} <- [
            {"basic", 140_000, []},
            {"plus", 160_000, [%{id: "skipper", amount: 30_000}]}
          ] do
        assert {:ok, _} =
                 Reservo.put_rate_plan(engine, id, key, %{
                   amount: amount,
                   currency: "EUR",
                   extras: extras,
                   attributes: %{"offered_extras" => ["spoof"]}
                 })
      end
    end

    start_supervised!({Reservo.Index, engine: engine, active_only: false})
    assert :ok = Reservo.Index.reload(engine.index)
    selection = Reservo.Selection.where(%{"group" => "included"})

    opts = %{
      facets: ["type", "offered_extras"],
      limit: 1,
      filters: %{
        "length" => {:between, 13.5, 15},
        "equipment" => {:contains_any, ["radio", "gps"]}
      }
    }

    assert {:ok, %{source: :index, entries: [%{total: nil}], facets: stats, next_cursor: cursor}} =
             Reservo.catalog(engine, selection, opts)

    assert stats == %{"type" => %{"catamaran" => 2}, "offered_extras" => %{"skipper" => 2}}

    assert {:ok, %{facets: ^stats}} =
             Reservo.catalog(engine, selection, Map.put(opts, :source, :storage))

    assert {:error, :invalid_query} =
             Reservo.catalog(engine, selection, %{filters: %{"group" => "excluded"}})

    query =
      Map.merge(opts, %{window: dates, min_total: %{amount: 150_000, currency: "EUR"}, limit: 10})

    assert {:ok, %{source: :index, entries: entries}} = Reservo.search(engine, selection, query)

    assert Enum.map(entries, &{&1.resource_id, &1.rate_plan_id}) == [
             {"a-boat", "plus"},
             {"b-boat", "plus"}
           ]

    assert {:ok, %{source: :storage, entries: ^entries}} =
             Reservo.search(engine, selection, Map.put(query, :source, :storage))

    assert {:ok, _} =
             Reservo.put_rate_plan(engine, "c-boat", "basic", %{currency: "EUR", amount: 200})

    assert :ok = Reservo.Index.reload(engine.index)

    assert {:ok, %{source: :index, entries: [%{resource_id: "a-boat", rate_plan_id: "plus"}]}} =
             Reservo.catalog(engine, selection, Map.put(opts, :cursor, cursor))

    assert {:ok, %{source: :storage, entries: [%{rate_plan_id: "plus"}]}} =
             Reservo.catalog(e, selection, Map.put(opts, :cursor, cursor))
  end

  defp register(engine, id, plan, rules \\ %{turnaround_seconds: 900}) do
    attrs = %Input{
      capacity: 8,
      time_zone: "Europe/Rome",
      attributes: %{"kind" => "car", "capacity_group" => 8},
      rules: rules
    }

    assert {:ok, _} = Reservo.register_resource(engine, attrs, id: id)
    assert {:ok, _} = Reservo.put_rate_plan(engine, id, plan, %{currency: "EUR", amount: 15_000})
  end

  defp interval_in_seconds(window) do
    {DateTime.to_unix(window.from), DateTime.to_unix(window.to)}
  end

  defp confirm_concurrently(engine, requests) do
    parent = self()

    tasks =
      Enum.map(requests, fn args ->
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :start -> Reservo.confirm(engine, args)
          end
        end)
      end)

    Enum.each(tasks, fn %{pid: pid} -> assert_receive {:ready, ^pid}, 1_000 end)
    Enum.each(tasks, &send(&1.pid, :start))
    Task.await_many(tasks, 10_000)
  end

  defp booking(resource, command) do
    %{
      resource_id: resource,
      rate_plan_id: "primary",
      party_size: 8,
      window: @window,
      caller_id: "operator",
      command_id: command,
      now: @now
    }
  end
end
