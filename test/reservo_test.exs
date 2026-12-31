defmodule ReservoTest do
  use ExUnit.Case, async: true

  alias Reservo.Resource.Input
  alias Reservo.Storage.Memory

  @now ~U[2027-01-01 00:00:00Z]
  @window %{from: ~U[2027-07-18 10:00:00Z], to: ~U[2027-07-18 14:00:00Z]}

  setup do
    store = start_supervised!({Memory, []})
    engine = Reservo.new(storage: {Memory, store})
    input = %Input{capacity: 8, time_zone: "Europe/Rome", rules: %{turnaround_seconds: 1800}}
    {:ok, _} = Reservo.register_resource(engine, input, id: "stella")
    {:ok, _} = Reservo.register_resource(engine, input, id: "luna")
    %{engine: engine}
  end

  test "a command replay returns the original event without a duplicate broadcast", %{
    engine: engine
  } do
    :ok = Reservo.subscribe(engine, {:resource, "stella"})
    :ok = Reservo.subscribe(engine, {:resource, "stella"})
    args = booking("stella", @window, "confirmation")

    assert {:ok, first} = Reservo.confirm(engine, args)
    instance = engine.id
    assert_receive {:reservo, ^instance, {:resource, "stella"}, 2}
    assert {:ok, replayed} = Reservo.confirm(engine, args)
    assert replayed == %{first | replayed?: true}
    refute_receive {:reservo, ^instance, {:resource, "stella"}, _}, 0
    assert {:error, :idempotency_conflict} = Reservo.confirm(engine, %{args | party_size: 2})
  end

  test "a failed move preserves the original and a cancellation keeps independent blocks", %{
    engine: engine
  } do
    {:ok, %{result: order}} = Reservo.confirm(engine, booking("stella", @window, "first"))
    {:ok, %{result: block}} = Reservo.block(engine, "luna", @window, now: @now)

    assert {:error, :slot_taken} =
             Reservo.reschedule(engine, order.id, 1, %{
               resource_id: "luna",
               window: @window,
               now: @now
             })

    assert {:ok, ^order} = Reservo.get_booking(engine, order.id)

    assert {:ok, %{status: :unavailable, reason: :slot_taken}} =
             Reservo.availability(
               engine,
               "stella",
               %{from: @window.to, to: ~U[2027-07-18 15:00:00Z]},
               now: @now
             )

    assert {:ok, %{result: %{status: :cancelled, version: 2}}} =
             Reservo.cancel(engine, order.id, 1, now: @now)

    assert {:ok, %{status: :unavailable, reason: :slot_taken}} =
             Reservo.availability(engine, "luna", @window, now: @now)

    assert {:ok, _} = Reservo.unblock(engine, block.id, now: @now)
    assert {:ok, %{status: :available}} = Reservo.availability(engine, "luna", @window, now: @now)
  end

  test "rescheduling keeps selected extras and recalculates the total", %{engine: engine} do
    {:ok, _} =
      Reservo.put_rate_plan(engine, "stella", "standard", %{
        currency: "EUR",
        unit: :booking,
        amount: 10_000,
        extras: [%{id: "catering", unit: :person, amount: 1_000}]
      })

    args =
      "stella"
      |> booking(@window, "with-catering")
      |> Map.delete(:agreed_total)
      |> Map.merge(%{rate_plan_id: "standard", extras: ["catering"]})

    assert {:ok, %{result: first}} = Reservo.confirm(engine, args)
    assert first.quote.total.amount == 11_000

    assert {:ok, %{result: moved}} =
             Reservo.reschedule(engine, first.id, first.version, %{
               window: @window,
               party_size: 2,
               now: @now
             })

    assert moved.quote.total.amount == 12_000
    assert moved.selected_extras == ["catering"]
  end

  test "an empty reschedule never replaces an existing allocation", %{engine: engine} do
    {:ok, %{result: first}} = Reservo.confirm(engine, booking("stella", @window, "empty-change"))
    assert {:error, :invalid_booking} = Reservo.reschedule(engine, first.id, 1, %{now: @now})
    assert {:ok, ^first} = Reservo.get_booking(engine, first.id)
  end

  test "a manual price persists only money fields and extra identifiers", %{engine: engine} do
    args = booking("stella", @window, "manual")
    invalid = Map.put(args, :extras, [%{description: "internal"}])
    assert {:error, :invalid_extras} = Reservo.confirm(engine, invalid)
    extended = put_in(args, [:agreed_total, :note], "internal")

    assert {:ok, %{result: booking}} =
             Reservo.confirm(engine, Map.put(extended, :extras, ["meal"]))

    assert booking.quote.total == args.agreed_total
    assert booking.selected_extras == ["meal"]
  end

  test "a guest-only change keeps the original window and rechecks capacity", %{engine: engine} do
    {:ok, %{result: first}} = Reservo.confirm(engine, booking("stella", @window, "change-size"))

    assert {:error, :capacity_exceeded} =
             Reservo.reschedule(engine, first.id, 1, %{party_size: 9, now: @now})

    assert {:ok, %{result: changed}} =
             Reservo.reschedule(engine, first.id, 1, %{party_size: 5, now: @now})

    assert changed.window == first.window
    assert changed.party_size == 5
    assert changed.quote == first.quote
    assert {:ok, %{occupied: [_]}} = Reservo.calendar(engine, "stella", @window)
  end

  test "the calendar excludes blocks that only intersect the requested turnaround", %{
    engine: engine
  } do
    later = %{from: @window.to, to: DateTime.add(@window.to, 300)}
    assert {:ok, _} = Reservo.block(engine, "stella", later)
    assert {:ok, %{occupied: []}} = Reservo.calendar(engine, "stella", @window)
    assert {:ok, %{occupied: [_]}} = Reservo.calendar(engine, "stella", later)

    assert {:ok, %{status: :unavailable, reason: :slot_taken}} =
             Reservo.availability(engine, "stella", @window, now: @now)
  end

  test "a deferred host can dispatch the persisted event", %{engine: engine} do
    :ok = Reservo.subscribe(engine, {:resource, "stella"})

    {:ok, %{events: [event]}} =
      Reservo.confirm(%{engine | dispatch: :deferred}, booking("stella", @window, "deferred"))

    instance = engine.id

    refute_receive {:reservo, ^instance, {:resource, "stella"}, _}, 0
    assert :ok = Reservo.dispatch(engine, event)
    assert_receive {:reservo, ^instance, {:resource, "stella"}, 2}
  end

  defp booking(id, window, command_id) do
    %{
      resource_id: id,
      window: window,
      party_size: 1,
      now: @now,
      caller_id: "owner",
      command_id: command_id,
      agreed_total: %{amount: 10_000, currency: "EUR"}
    }
  end
end
