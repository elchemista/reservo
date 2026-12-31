defmodule Reservo.Calendar do
  @moduledoc false

  alias Reservo.{Allocation, Availability, Catalog, Command, Window}
  alias Reservo.Storage.Slice
  alias Reservo.Window.Request

  def block(engine, id, input, opts) do
    with true <- Command.valid_id?(id),
         {:ok, window} <- Window.cast(input) do
      args = Map.merge(opts, %{resource_id: id, window: window})

      Command.run(engine, :block, args, fn adapter, reader, _now ->
        build_block(adapter, reader, id, window)
      end)
    else
      false -> {:error, :invalid_resource}
      error -> error
    end
  end

  def unblock(engine, id, opts) do
    if Command.valid_id?(id) do
      Command.run(engine, :unblock, Map.put(opts, :block_id, id), &release_block(&1, &2, id, &3))
    else
      {:error, :invalid_block}
    end
  end

  defp build_block(adapter, reader, id, window) do
    with {:ok, bundle} <-
           Catalog.bundle(adapter, reader, id, %Slice{window: window, selection: []}),
         :ok <- active(bundle.resource),
         :ok <- without_overlap(bundle.allocations, window) do
      block = %Allocation{id: Command.id(), resource_id: id, window: window}

      {:ok, block, [{:allocate, block}], %{id => bundle.resource.revision}, %{id => :allocated},
       :block_created}
    end
  end

  defp release_block(adapter, reader, id, now) do
    with {:ok, block} <- adapter.fetch(reader, {:block, id}),
         :ok <- not_released(block),
         {:ok, resource} <- adapter.fetch(reader, {:resource, block.resource_id}) do
      released = %{block | released_at: now}
      id = resource.id

      {:ok, released, [{:release, released}], %{id => resource.revision}, %{id => :released},
       :block_released}
    end
  end

  def availability(adapter, reader, id, input, opts) do
    with %DateTime{} = now <- Map.get(opts, :now, DateTime.utc_now()),
         {:ok, request} <- Request.cast(input),
         {:ok, bundle} <-
           Catalog.bundle(adapter, reader, id, %Slice{
             window: Request.bounds(request),
             selection: []
           }),
         {:ok, window} <- Request.resolve(request, bundle.resource) do
      resource = bundle.resource
      party_size = Map.get(opts, :party_size, 1)

      case Availability.check(resource, window, bundle.allocations, party_size, now) do
        {:ok, occupied} ->
          {:ok,
           %{
             status: :available,
             window: window,
             occupied: occupied,
             revision: resource.revision,
             source: :storage,
             as_of: now
           }}

        {:error, reason} ->
          {:ok,
           %{
             status: if(reason == :availability_unknown, do: :unknown, else: :unavailable),
             reason: reason,
             window: window,
             revision: resource.revision,
             source: :storage,
             as_of: now
           }}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_query}
    end
  end

  def view(adapter, reader, id, input) do
    with {:ok, window} <- Window.cast(input),
         {:ok, bundle} <-
           Catalog.bundle(adapter, reader, id, %Slice{window: window, selection: []}) do
      entries =
        bundle.allocations
        |> Enum.filter(&Window.overlaps?(&1.window, window))
        |> Enum.sort_by(& &1.window.from, DateTime)

      occupied = Enum.map(entries, & &1.window)

      {:ok,
       %{
         window: window,
         occupied: occupied,
         allocations: entries,
         blocks: Enum.filter(entries, &is_nil(&1.booking_id)),
         revision: bundle.resource.revision,
         source: :storage,
         as_of: DateTime.utc_now()
       }}
    end
  end

  defp active(%{active: true}), do: :ok
  defp active(_), do: {:error, :inactive_resource}

  defp not_released(%Allocation{released_at: nil}), do: :ok
  defp not_released(_), do: {:error, :invalid_transition}

  defp without_overlap(allocations, window) do
    if Enum.any?(allocations, &Window.overlaps?(&1.window, window)),
      do: {:error, :slot_taken},
      else: :ok
  end
end
