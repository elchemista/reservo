defmodule Reservo.CommandRecoveryTest do
  use ExUnit.Case, async: true

  alias Reservo.Resource.Input
  alias Reservo.Storage.Memory

  defmodule UncertainStore do
    @behaviour Reservo.Storage

    def snapshot({pid, _}, read), do: Memory.snapshot(pid, read)
    defdelegate fetch(reader, key), to: Memory
    defdelegate scan(reader, selector, page), to: Memory
    defdelegate load(reader, ids, slice), to: Memory

    def commit({pid, :lost_reply}, changes) do
      {:ok, _} = Memory.commit(pid, changes)
      {:error, :commit_unknown}
    end

    def commit({_, :lost_request}, _changes), do: {:error, :commit_unknown}
  end

  setup do
    pid = start_supervised!({Memory, []})
    engine = Reservo.new(storage: {Memory, pid})
    input = %Input{capacity: 4, time_zone: "Etc/UTC"}
    {:ok, _} = Reservo.register_resource(engine, input, id: "luna")
    {:ok, _} = Reservo.put_rate_plan(engine, "luna", "day", %{amount: 1000, currency: "EUR"})
    :ok = Reservo.subscribe(engine, {:resource, "luna"})

    request = %{
      caller_id: "portal",
      command_id: "order",
      resource_id: "luna",
      rate_plan_id: "day",
      party_size: 1,
      now: ~U[2032-01-01 10:00:00Z],
      window: %{from: ~U[2032-06-01 10:00:00Z], to: ~U[2032-06-01 13:00:00Z]}
    }

    %{engine: engine, request: request, pid: pid}
  end

  test "a lost commit reply recovers the original booking and event without republishing", %{
    engine: e,
    request: r,
    pid: pid
  } do
    uncertain = %{e | storage: {UncertainStore, {pid, :lost_reply}}}

    assert {:ok, %{replayed?: true, events: [_], result: booking} = recovered} =
             Reservo.confirm(uncertain, r)

    assert {:ok, stored} = Reservo.get_receipt(e, r.caller_id, r.command_id)
    assert recovered == %{stored | replayed?: true}
    assert {:ok, ^recovered} = Reservo.confirm(e, %{r | now: DateTime.add(r.now, 1)})
    assert {:error, :idempotency_conflict} = Reservo.confirm(e, %{r | party_size: 2})
    assert {:ok, [^booking]} = Reservo.list_bookings(e, "luna", r.window)
    assert {:ok, %{revision: 3}} = Reservo.get_resource(e, "luna")
    refute_receive {:reservo, _, _, _}, 0
  end

  test "an unknown outcome without a receipt leaves the same key safe to retry", %{
    engine: e,
    request: r,
    pid: pid
  } do
    uncertain = %{e | storage: {UncertainStore, {pid, :lost_request}}}
    assert {:error, :commit_unknown} = Reservo.confirm(uncertain, r)
    assert {:error, :not_found} = Reservo.get_receipt(e, r.caller_id, r.command_id)
    assert {:ok, []} = Reservo.list_bookings(e, "luna", r.window)
    refute_receive {:reservo, _, _, _}, 0

    assert {:ok, %{replayed?: false} = receipt} = Reservo.confirm(e, r)
    assert_receive {:reservo, _, {:resource, "luna"}, 3}
    assert {:ok, replay} = Reservo.confirm(e, r)
    assert replay == %{receipt | replayed?: true}
    refute_receive {:reservo, _, _, _}, 0
  end
end
