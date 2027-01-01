defmodule Reservo.Storage.ContractTest do
  @moduledoc """
  Reusable ExUnit checks for a `Reservo.Storage` implementation.

      defmodule MyApp.StorageTest do
        use ExUnit.Case

        setup do
          %{engine: Reservo.new(storage: {MyApp.Storage, test_store()})}
        end

        use Reservo.Storage.ContractTest, adapter: MyApp.Storage
      end

  Supply a disposable store through the `:engine` context key. Tests create
  resources and commands under random IDs and leave them in that store. Its
  clients must be able to write concurrently from independent processes, outside
  a shared transaction. Test crash recovery and deployment-specific durability
  separately. The in-memory adapter is suitable for testing these checks.
  """

  alias Reservo.{Command, Resource, Window}
  alias Reservo.Storage.{ChangeSet, Receipt}

  @doc "Adds the storage contract cases to an ExUnit case with an engine fixture."
  defmacro __using__(opts) do
    adapter = Keyword.fetch!(opts, :adapter)

    quote do
      describe "Reservo storage contract" do
        alias Reservo.Storage.ContractTest, as: Contract

        setup %{engine: engine} do
          assert {unquote(adapter), _} = engine.storage
          refute Reservo.Engine.in_transaction?(engine)
          %{request: Contract.request(engine)}
        end

        test "only one concurrent booking can occupy an interval", %{engine: e, request: r} do
          results =
            Contract.race(fn i ->
              Reservo.confirm(e, %{r | command_id: "book-" <> Integer.to_string(i)})
            end)

          assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
          assert Enum.count(results, &(&1 == {:error, :slot_taken})) == length(results) - 1

          assert {:ok, %{revision: 2, allocations: [allocation]}} =
                   Reservo.calendar(e, r.resource_id, r.window)

          assert allocation.booking_id == winner.result.id
        end

        test "concurrent retries share one receipt and stable event IDs", %{engine: e, request: r} do
          results = Contract.race(fn _ -> Reservo.confirm(e, r) end)
          assert [{:ok, original}] = Enum.filter(results, &match?({:ok, %{replayed?: false}}, &1))
          assert [_] = original.events

          assert Enum.count(results, &(&1 == {:ok, %{original | replayed?: true}})) ==
                   length(results) - 1

          assert {:ok, ^original} = Reservo.get_receipt(e, r.caller_id, r.command_id)
          assert {:error, :idempotency_conflict} = Reservo.confirm(e, %{r | party_size: 2})

          assert {:ok, %{revision: 2, occupied: [_]}} =
                   Reservo.calendar(e, r.resource_id, r.window)
        end

        test "a stale or conflicting commit rolls back releases, revisions and receipt", %{
          engine: e,
          request: r
        } do
          {adapter, store} = e.storage
          dest = Contract.register(e)
          assert {:ok, %{result: block}} = Reservo.block(e, r.resource_id, r.window)
          assert {:ok, _} = Reservo.block(e, dest, r.window)
          changes = Contract.transfer(r, block, dest)

          stale = %{
            changes
            | expected: Map.put(changes.expected, dest, 1),
              receipt: %{changes.receipt | revisions: Map.put(changes.receipt.revisions, dest, 2)}
          }

          assert {:error, :stale_revision} = adapter.commit(store, stale)
          assert {:error, :slot_taken} = adapter.commit(store, changes)
          assert {:error, :not_found} = Reservo.get_receipt(e, r.caller_id, r.command_id)

          assert {:ok, %{revision: 2, blocks: [^block]}} =
                   Reservo.calendar(e, r.resource_id, r.window)

          assert {:ok, %{revision: 2, blocks: [_]}} = Reservo.calendar(e, dest, r.window)
        end

        test "a transfer updates both calendars once and can be replayed", %{
          engine: e,
          request: r
        } do
          dest = Contract.register(e)
          assert {:ok, %{result: booking}} = Reservo.confirm(e, r)
          move = %{resource_id: dest, command_id: "move", caller_id: r.caller_id}
          assert {:ok, receipt} = Reservo.reschedule(e, booking.id, 1, move)
          assert {:ok, replay} = Reservo.reschedule(e, booking.id, 1, move)
          assert replay == %{receipt | replayed?: true}

          assert {:ok, %{revision: 3, occupied: []}} =
                   Reservo.calendar(e, r.resource_id, r.window)

          assert {:ok, %{revision: 2, occupied: [_]}} = Reservo.calendar(e, dest, r.window)
          assert {:ok, current} = Reservo.get_booking(e, booking.id)
          assert current == receipt.result and current.resource_id == dest
        end

        test "an expired hold cannot be converted and frees the interval", %{
          engine: e,
          request: r
        } do
          expiry = DateTime.add(DateTime.utc_now(), 1, :second)
          hold = Map.merge(r, %{command_id: "hold", expires_at: expiry})
          assert {:ok, %{result: held}} = Reservo.hold(e, hold)
          assert {:error, :slot_taken} = Reservo.confirm(e, r)
          Process.sleep(max(0, DateTime.diff(expiry, DateTime.utc_now(), :millisecond) + 5))
          assert {:error, :hold_expired} = Reservo.confirm_hold(e, held.id, 1)
          assert {:ok, _} = Reservo.confirm(e, r)

          assert {:ok, %{revision: 3, occupied: [_]}} =
                   Reservo.calendar(e, r.resource_id, r.window)
        end
      end
    end
  end

  @doc false
  def register(engine) do
    id = Command.id()

    {:ok, _} =
      Reservo.register_resource(engine, %Resource.Input{capacity: 4, time_zone: "Etc/UTC"},
        id: id
      )

    id
  end

  @doc false
  def request(engine) do
    from = DateTime.new!(Date.add(Date.utc_today(), 14), ~T[10:00:00], "Etc/UTC")

    %{
      resource_id: register(engine),
      window: %Window{from: from, to: DateTime.add(from, 3, :hour)},
      caller_id: Command.id(),
      command_id: "book",
      agreed_total: %{amount: 1000, currency: "EUR"},
      party_size: 1
    }
  end

  @doc false
  def race(fun) do
    tasks =
      for i <- 1..4 do
        Task.async(fn ->
          receive do
            :go -> fun.(i)
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 15_000)
  end

  # Exercise the adapter directly. The public API would detect the conflict
  # before ever attempting a release, leaving rollback untested.
  @doc false
  def transfer(request, block, dest) do
    replacement = %{block | resource_id: dest, id: Command.id()}

    receipt = %Receipt{
      caller_id: request.caller_id,
      command_id: request.command_id,
      fingerprint: "transfer",
      revisions: %{block.resource_id => 3, dest => 3},
      result: replacement,
      events: []
    }

    %ChangeSet{
      caller_id: receipt.caller_id,
      command_id: receipt.command_id,
      fingerprint: receipt.fingerprint,
      expected: %{block.resource_id => 2, dest => 2},
      operations: [
        {:release, %{block | released_at: DateTime.utc_now()}},
        {:allocate, replacement}
      ],
      receipt: receipt
    }
  end
end
