defmodule Reservo.Events do
  @moduledoc false
  alias Reservo.{Cluster, Engine, Event}

  def subscribe(%Engine{id: instance}, {type, id} = topic)
      when type in [:resource, :booking] and is_binary(id) do
    key = {instance, topic}

    unless key in Registry.keys(Reservo.Registry, self()) do
      {:ok, _} = Registry.register(Reservo.Registry, key, nil)
    end

    :ok
  end

  def subscribe(_, _), do: {:error, :invalid_topic}

  def unsubscribe(%Engine{id: instance}, topic),
    do: Registry.unregister(Reservo.Registry, {instance, topic})

  def dispatch(%Engine{} = engine, %Event{schema_version: 1} = event) do
    dispatch_local(engine.id, event)
    Cluster.broadcast(engine, event)
  end

  def dispatch(_, %Event{}), do: {:error, :unsupported_event_version}
  def dispatch(_, _), do: {:error, :invalid_event}

  # Incoming events end here. Never forward a received signal to the cluster.
  def dispatch_local(instance, %Event{schema_version: 1} = event) do
    Registry.dispatch(Reservo.Registry, {instance, :changes}, fn indexes ->
      Enum.each(indexes, fn {pid, counter} ->
        # Readers must see the pending write even before the index handles its mailbox.
        ticket = :atomics.add_get(counter, 1, 1)
        send(pid, {:reservo_changes, ticket, event})
      end)
    end)

    for %{resource_id: id, revision: revision} <- event.changes do
      signal(instance, {:resource, id}, revision)
    end

    if event.booking_id do
      signal(instance, {:booking, event.booking_id}, event.booking_version)
    end

    :ok
  end

  defp signal(instance, topic, revision),
    do: broadcast({instance, topic}, {:reservo, instance, topic, revision})

  defp broadcast(key, message) do
    Registry.dispatch(Reservo.Registry, key, fn entries ->
      Enum.each(entries, fn {pid, _} -> send(pid, message) end)
    end)
  end
end
