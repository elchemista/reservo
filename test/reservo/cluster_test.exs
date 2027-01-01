defmodule Reservo.ClusterTest do
  use ExUnit.Case, async: false

  alias Reservo.{Cluster, Index}
  alias Reservo.Resource.Input
  alias Reservo.Storage.Memory

  @groups __MODULE__.Groups
  @group_opts [name: @groups, shards: 1, log: false]

  setup do
    store = start_supervised!({Memory, []})
    storage = {Memory, store}
    engine = Reservo.new(storage: storage, id: "fleet", cluster: {Group, @groups}, index: true)
    %{engine: engine}
  end

  test "local is the default and invalid cluster settings fail early", %{engine: e} do
    local = Reservo.new(storage: e.storage)
    assert local.cluster == :local
    assert :ignore = Cluster.start_link(engine: local)
    assert_raise ArgumentError, fn -> Reservo.new(storage: e.storage, cluster: {Group, nil}) end
    assert_raise ArgumentError, fn -> Reservo.new(storage: e.storage, cluster: :unknown) end
  end

  test "starting a receiver before its group fails explicitly", %{engine: e} do
    assert {:error, {{:group_join_failed, @groups, :not_running}, _}} =
             start_supervised({Cluster, engine: e})
  end

  test "a missing group cannot turn a committed write into an error", %{engine: e} do
    handler = make_ref()
    event = [:reservo, :cluster, :dropped]
    :ok = :telemetry.attach(handler, event, &__MODULE__.observe_drop/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = Reservo.subscribe(e, {:resource, "luna"})
    assert {:ok, receipt} = register(e)
    assert_receive {:dropped, %{count: 1}, %{reason: reason}}
    assert is_atom(reason)
    assert_receive {:reservo, "fleet", {:resource, "luna"}, 1}
    assert {:ok, ^receipt} = Reservo.get_receipt(e, receipt.caller_id, receipt.command_id)
  end

  def observe_drop(_event, measurements, metadata, caller) do
    if caller == self(), do: send(caller, {:dropped, measurements, metadata})
    :ok
  end

  test "one receiver per engine rejoins after Group loses its membership table", %{engine: e} do
    start_supervised!({Group, @group_opts})
    relay = start_supervised!({Cluster, engine: e})
    assert {:error, {:already_started, ^relay}} = Cluster.start_link(engine: e)
    key = Cluster.topic(e.id)
    assert [{^relay, _}] = Group.members(@groups, key)
    :ok = stop_supervised({Group, @groups})
    start_supervised!({Group, @group_opts})
    eventually(fn -> match?([{^relay, _}], Group.members(@groups, key)) end)
  end

  test "only the right instance and event version reach local subscribers", %{engine: e} do
    start_supervised!({Group, @group_opts})
    relay = start_supervised!({Cluster, engine: e})
    :ok = Reservo.subscribe(e, {:resource, "luna"})
    {:ok, %{events: [event]}} = register(e)
    assert_receive {:reservo, "fleet", {:resource, "luna"}, 1}
    send(relay, {:reservo_event, Cluster.topic("other"), event})
    send(relay, {:reservo_event, Cluster.topic(e.id), %{event | schema_version: 99}})
    :sys.get_state(relay)
    refute_receive {:reservo, _, _, _}, 0
  end

  test "repeat subscriptions are idempotent and unsubscribe stops local delivery", %{engine: e} do
    start_supervised!({Group, @group_opts})
    :ok = Reservo.subscribe(e, {:resource, "luna"})
    :ok = Reservo.subscribe(e, {:resource, "luna"})
    {:ok, %{events: [event]}} = register(e)
    assert_receive {:reservo, "fleet", {:resource, "luna"}, 1}
    refute_receive {:reservo, _, _, _}, 0
    assert {:error, :invalid_topic} = Reservo.subscribe(e, {:other, "luna"})
    assert {:error, :invalid_event} = Reservo.dispatch(e, :invalid)
    :ok = Reservo.unsubscribe(e, {:resource, "luna"})
    :ok = Reservo.dispatch(e, event)
    refute_receive {:reservo, _, _, _}, 0
  end

  describe "two connected BEAM nodes" do
    @describetag :distributed
    if not Node.alive?() or not :net_kernel.longnames(),
      do: @describetag(skip: "run with elixir --name reservo_test@127.0.0.1 -S mix test")

    setup %{engine: e} = context do
      interval = Map.get(context, :interval, 120_000)
      start_supervised!({Group, @group_opts})
      start_supervised!({Cluster, engine: e})
      {:ok, _} = register(e)
      {:ok, _} = Reservo.put_rate_plan(e, "luna", "day", %{amount: 1000, currency: "EUR"})
      start_supervised!({Index, engine: e, interval: interval})
      :ok = Index.reload(e.index)
      :ok = Reservo.subscribe(e, {:resource, "luna"})
      :ok = Reservo.subscribe(%{e | id: "other"}, {:resource, "luna"})

      # Both nodes use the same test store PID. The second VM has its own Registry.
      peer = peer_with_relay(e)
      from = DateTime.new!(Date.add(Date.utc_today(), 10), ~T[10:00:00], "Etc/UTC")
      window = %{from: from, to: DateTime.add(from, 3, :hour)}

      request = %{
        resource_id: "luna",
        rate_plan_id: "day",
        party_size: 1,
        window: window,
        command_id: "order"
      }

      search = fn -> Reservo.search(e, [{"luna", "day"}], %{window: window}) end
      %{peer: peer, request: request, search: search}
    end

    test "a remote commit updates ETS, respects deferral and never echoes",
         %{engine: e, peer: peer, request: request, search: search} do
      assert {:ok, %{source: :index, entries: [_]}} = search.()
      assert {:ok, %{result: booking}} = :peer.call(peer, Reservo, :confirm, [e, request])
      assert_receive {:reservo, "fleet", {:resource, "luna"}, 3}, 3000
      assert {:ok, %{entries: []}} = search.()
      eventually(fn -> match?({:ok, %{source: :index, entries: []}}, search.()) end)
      assert {:ok, %{replayed?: true}} = :peer.call(peer, Reservo, :confirm, [e, request])
      :ok = Reservo.subscribe(e, {:booking, booking.id})
      deferred = %{e | dispatch: :deferred}

      assert {:ok, %{events: [event]}} =
               :peer.call(peer, Reservo, :cancel, [deferred, booking.id, 1])

      refute_receive {:reservo, _, _, _}, 100
      assert {:ok, %{source: :index, entries: []}} = search.()
      assert :ok = :peer.call(peer, Reservo, :dispatch, [e, event])
      assert_receive {:reservo, "fleet", {:resource, "luna"}, 4}, 3000
      assert_receive {:reservo, "fleet", {:booking, _}, 2}, 3000
      eventually(fn -> match?({:ok, %{source: :index, entries: [_]}}, search.()) end)
      refute_receive {:reservo, _, _, _}, 100
    end

    test "a local commit invalidates the other node's index without an echo",
         %{engine: e, peer: peer, request: request} do
      child = {Index, engine: e, interval: 120_000}
      {:ok, _} = :peer.call(peer, Supervisor, :start_child, [Reservo.Supervisor, child])
      :ok = :peer.call(peer, Index, :reload, [e.index])
      args = [e, [{"luna", "day"}], %{window: request.window}]
      search = fn -> :peer.call(peer, Reservo, :search, args) end
      assert {:ok, %{source: :index, entries: [_]}} = search.()

      assert {:ok, receipt} = Reservo.confirm(e, request)
      assert_receive {:reservo, "fleet", {:resource, "luna"}, 3}
      eventually(fn -> match?({:ok, %{source: :index, entries: []}}, search.()) end)
      assert {:ok, replay} = :peer.call(peer, Reservo, :confirm, [e, request])
      assert replay == %{receipt | replayed?: true}
      refute_receive {:reservo, _, _, _}, 100
    end

    test "competing nodes agree on a single winner for the last slot",
         %{engine: e, peer: peer, request: request} do
      other = %{request | command_id: "other"}
      remote = Task.async(fn -> :peer.call(peer, Reservo, :confirm, [e, other]) end)
      results = [Reservo.confirm(e, request), Task.await(remote)]

      assert [{:error, :slot_taken}, {:ok, winner}] = Enum.sort(results)
      assert {:ok, [booking]} = Reservo.list_bookings(e, "luna", request.window)
      assert booking == winner.result

      assert {:ok, ^winner} =
               :peer.call(peer, Reservo, :get_receipt, [e, winner.caller_id, winner.command_id])

      assert_receive {:reservo, "fleet", {:resource, "luna"}, 3}, 3000
      refute_receive {:reservo, _, _, _}, 100
    end

    @tag interval: 250
    test "storage prevents a second booking and reconciliation repairs a missed signal",
         %{engine: e, peer: peer, request: request, search: search} do
      :ok = stop_supervised({Cluster, e.id})
      key = Cluster.topic(e.id)
      eventually(fn -> length(:peer.call(peer, Group, :members, [@groups, key])) == 1 end)
      assert {:ok, %{source: :index, entries: [_]}} = search.()
      assert {:ok, original} = :peer.call(peer, Reservo, :confirm, [e, request])
      assert {:error, :slot_taken} = Reservo.confirm(e, %{request | command_id: "another"})
      assert {:ok, replay} = Reservo.confirm(e, request)
      assert replay == %{original | replayed?: true}
      eventually(fn -> match?({:ok, %{source: :index, entries: []}}, search.()) end)
      refute_receive {:reservo, _, _, _}, 0
    end
  end

  defp register(engine) do
    Reservo.register_resource(engine, %Input{capacity: 8, time_zone: "Etc/UTC"}, id: "luna")
  end

  defp peer_with_relay(engine) do
    peer = Reservo.TestPeer.start()
    true = :peer.call(peer, Node, :set_cookie, [Node.get_cookie()])
    true = :peer.call(peer, Node, :connect, [node()])

    for child <- [{Group, @group_opts}, {Cluster, engine: engine}] do
      {:ok, _} = :peer.call(peer, Supervisor, :start_child, [Reservo.Supervisor, child])
    end

    key = Cluster.topic(engine.id)
    eventually(fn -> length(Group.members(@groups, key)) == 2 end)
    eventually(fn -> length(:peer.call(peer, Group, :members, [@groups, key])) == 2 end)
    peer
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, attempts) do
    unless check.() do
      Process.sleep(40)
      eventually(check, attempts - 1)
    end
  end
end
