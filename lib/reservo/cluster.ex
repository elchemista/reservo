defmodule Reservo.Cluster do
  @moduledoc """
  Forwards committed changes to local indexes and subscribers on other nodes.

  Add the optional `{:group, "~> 0.3.2"}` dependency to the host. Connect BEAM
  nodes using the host's discovery mechanism. Start the children in this order.

      engine = Reservo.new(storage: {MyStore, opts}, id: "fleet",
        cluster: {Group, MyApp.Groups}, index: true)

      children = [
        {Group, name: MyApp.Groups},
        {Reservo.Cluster, engine: engine},
        {Reservo.Index, engine: engine}
      ]

  A Group instance can serve many engines. Run one relay per engine on every
  node, with a matching Group name, engine ID and shared authoritative store.
  The index is optional. With the default `cluster: :local` the relay is ignored.

  Membership and notifications are best effort. A new node or a disconnected
  peer can miss changes. The index reconciles with storage periodically.
  Commands always use the storage adapter's atomic commit.
  """

  use GenServer
  alias Reservo.{Engine, Event, Events}
  @compile {:no_warn_undefined, Group}

  @type config :: :local | {Group, atom()}
  @retry_ms 1_000

  @doc false
  def config!(:local), do: :local

  def config!({Group, name} = config) when is_atom(name) and name not in [nil, true, false] do
    unless Code.ensure_loaded?(Group) and function_exported?(Group, :monitor_generation, 1) do
      raise ArgumentError,
            "cluster support requires {:group, \"~> 0.3.2\"} in the host application"
    end

    config
  end

  def config!(_), do: raise(ArgumentError, "expected cluster: :local or cluster: {Group, name}")

  @doc false
  def child_spec(opts) do
    engine = Keyword.fetch!(opts, :engine)
    %{id: {__MODULE__, engine.id}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Starts the receiver for one engine on this node."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.fetch!(opts, :engine) do
      %Engine{cluster: :local} ->
        :ignore

      %Engine{id: id, cluster: {Group, name}} ->
        GenServer.start_link(__MODULE__, {name, id},
          name: {:via, Registry, {Reservo.Cluster.Registry, id}}
        )
    end
  end

  @doc false
  def broadcast(%Engine{cluster: :local}, _event), do: :ok

  def broadcast(%Engine{id: id, cluster: {Group, name}}, event) do
    key = topic(id)
    # Local delivery happened synchronously. A busy link must neither block
    # a writer nor force a disconnect of the host application's other traffic.
    for {pid, _} <- Group.members(name, key), node(pid) != node() do
      case Process.send(pid, {:reservo_event, key, event}, [:noconnect, :nosuspend]) do
        :ok -> :ok
        reason -> dropped(reason)
      end
    end

    :ok
  rescue
    error -> dropped(error.__struct__)
  catch
    :exit, _ -> dropped(:exit)
  end

  defp dropped(reason) do
    :telemetry.execute([:reservo, :cluster, :dropped], %{count: 1}, %{reason: reason})
    :ok
  end

  @doc false
  def topic(id) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(id, [:deterministic]))
    "reservo/v1/" <> Base.url_encode64(digest, padding: false)
  end

  @impl true
  def init({name, id}) do
    state = %{id: id, name: name, key: topic(id), monitor: nil}

    case join(state) do
      {:ok, joined} -> {:ok, joined}
      {:error, reason} -> {:stop, {:group_join_failed, name, reason}}
    end
  end

  @impl true
  def handle_info({:reservo_event, key, %Event{schema_version: 1} = event}, %{key: key} = state) do
    Events.dispatch_local(state.id, event)
    {:noreply, state}
  end

  # Group's ETS owner can be replaced without stopping its clients.
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state) do
    handle_info(:rejoin, %{state | monitor: nil})
  end

  def handle_info(:rejoin, %{monitor: nil} = state) do
    case join(state) do
      {:ok, joined} ->
        {:noreply, joined}

      {:error, _} ->
        Process.send_after(self(), :rejoin, @retry_ms)
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp join(state) do
    with {:ok, _, ref} <- Group.monitor_generation(state.name) do
      case subscribe(state) do
        :ok ->
          {:ok, %{state | monitor: ref}}

        {:error, _} = error ->
          Process.demonitor(ref, [:flush])
          error
      end
    end
  end

  defp subscribe(state) do
    Group.join(state.name, state.key)
  rescue
    _ in ArgumentError -> {:error, :not_running}
  catch
    :exit, _ -> {:error, :not_running}
  end
end
