defmodule Reservo.Storage.Memory do
  @moduledoc """
  In-memory implementation of the storage contract for development and adapter comparisons.

  The process owns the data and serializes commits. Stopping it discards all records.
  """

  use GenServer
  @behaviour Reservo.Storage

  alias Reservo.{Allocation, Availability, Window}
  alias Reservo.Search.Hours
  alias Reservo.Storage.{Batch, Bundle, ChangeSet, Page, Receipt, Selector, Slice}

  @doc "Starts an isolated in-memory store."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, :ok, opts)

  @impl Reservo.Storage
  def snapshot(server, fun) do
    reader = Map.put(GenServer.call(server, :snapshot), :snapshot_id, make_ref())
    fun.(reader)
  end

  @impl Reservo.Storage
  def fetch(state, {:bookings, id, window}) do
    {:ok,
     Enum.filter(
       Map.values(state.bookings),
       &(&1.resource_id == id and Window.overlaps?(&1.window, window))
     )}
  end

  def fetch(state, key) do
    value =
      case key do
        {:resource, id} -> Map.get(state.resources, id)
        {:booking, id} -> Map.get(state.bookings, id)
        {:block, id} -> find_block(state, id)
        {:command, caller, id} -> Map.get(state.commands, {caller, id})
      end

    if value, do: {:ok, value}, else: {:error, :not_found}
  end

  @impl Reservo.Storage
  def scan(%{snapshot_id: id} = state, %Selector{} = selection, %Page{
        limit: limit,
        cursor: cursor
      })
      when is_integer(limit) and limit > 0 do
    case cursor do
      nil ->
        scan_page(state, selection, limit, nil)

      {^id, ^selection, after_id} when is_binary(after_id) ->
        scan_page(state, selection, limit, after_id)

      _ ->
        {:error, :invalid_cursor}
    end
  end

  def scan(_, _, _), do: {:error, :invalid_cursor}

  defp scan_page(state, selection, limit, cursor) do
    entries =
      state.resources
      |> Enum.filter(fn {id, resource} ->
        (is_nil(cursor) or id > cursor) and candidate?(resource, selection)
      end)
      |> Enum.map(fn {id, resource} -> {id, resource.revision} end)
      |> Enum.sort()
      |> Enum.take(limit + 1)

    {page, remaining} = Enum.split(entries, limit)
    next_cursor = if remaining != [], do: {state.snapshot_id, selection, elem(List.last(page), 0)}
    {:ok, %Batch{entries: page, cursor: next_cursor}}
  end

  @impl Reservo.Storage
  def load(state, ids, %Slice{} = slice) do
    id_set = MapSet.new(ids)

    plans = selected_plans(state.plans, id_set, slice.selection)

    allocations =
      if slice.allocations?, do: active_allocations(state, id_set, slice.window), else: %{}

    bundles =
      for id <- Enum.uniq(ids), resource = Map.get(state.resources, id), resource do
        %Bundle{
          resource: resource,
          rate_plans: Map.get(plans, id, []),
          allocations: Map.get(allocations, id, [])
        }
      end

    {:ok, bundles}
  end

  @impl Reservo.Storage
  def commit(server, %ChangeSet{} = changes), do: GenServer.call(server, {:commit, changes})

  @impl GenServer
  def init(:ok),
    do: {:ok, %{resources: %{}, plans: %{}, bookings: %{}, allocations: %{}, commands: %{}}}

  @impl GenServer
  def handle_call(:snapshot, _from, state), do: {:reply, state, state}

  def handle_call({:commit, changes}, _from, state) do
    key = {changes.caller_id, changes.command_id}

    case Map.fetch(state.commands, key) do
      {:ok, %Receipt{fingerprint: digest} = receipt} when digest == changes.fingerprint ->
        {:reply, {:ok, %{receipt | replayed?: true}}, state}

      {:ok, _} ->
        {:reply, {:error, :idempotency_conflict}, state}

      :error ->
        commit_new(state, changes, key)
    end
  end

  defp commit_new(state, changes, key) do
    with :ok <- check_revisions(state.resources, changes.expected),
         {:ok, updated} <- apply_operations(state, changes.operations) do
      resources =
        Enum.reduce(changes.receipt.revisions, updated.resources, fn {id, revision}, acc ->
          Map.update!(acc, id, &%{&1 | revision: revision})
        end)

      new_state = %{
        updated
        | resources: resources,
          commands: Map.put(updated.commands, key, changes.receipt)
      }

      {:reply, {:ok, changes.receipt}, new_state}
    else
      error -> {:reply, error, state}
    end
  end

  defp check_revisions(resources, expected) do
    valid? =
      Enum.all?(expected, fn {id, revision} ->
        case Map.fetch(resources, id) do
          :error -> revision == :absent
          {:ok, resource} -> revision == resource.revision
        end
      end)

    if valid?, do: :ok, else: {:error, :stale_revision}
  end

  defp apply_operations(state, operations) do
    Enum.reduce_while(operations, {:ok, state}, fn operation, {:ok, state} ->
      case apply_operation(state, operation) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    end)
  end

  defp apply_operation(state, {:put_resource, resource}),
    do: {:ok, put_in(state.resources[resource.id], resource)}

  defp apply_operation(state, {:append_rate_plan, plan}),
    do: {:ok, put_in(state.plans[{plan.resource_id, plan.id}], plan)}

  defp apply_operation(state, {:put_booking, booking}),
    do: {:ok, put_in(state.bookings[booking.id], booking)}

  defp apply_operation(state, {:release, allocation}) do
    case Map.get(state.allocations, allocation.id) do
      %Allocation{resource_id: id, booking_id: booking, released_at: nil}
      when id == allocation.resource_id and booking == allocation.booking_id ->
        if Allocation.active?(state.allocations[allocation.id], DateTime.utc_now()),
          do: {:ok, put_in(state.allocations[allocation.id], allocation)},
          else: {:error, :hold_expired}

      _ ->
        {:error, :stale_revision}
    end
  end

  defp apply_operation(state, {:allocate, allocation}) do
    conflict? =
      Enum.any?(state.allocations, fn {_, existing} ->
        existing.resource_id == allocation.resource_id and
          Allocation.active?(existing, DateTime.utc_now()) and
          Window.overlaps?(existing.window, allocation.window)
      end)

    cond do
      not Allocation.active?(allocation, DateTime.utc_now()) -> {:error, :hold_expired}
      conflict? -> {:error, :slot_taken}
      true -> {:ok, put_in(state.allocations[allocation.id], allocation)}
    end
  end

  defp overlaps_slice?(_allocation, _resources, nil), do: true

  defp overlaps_slice?(allocation, resources, window) do
    bounds = Availability.bounds(Map.fetch!(resources, allocation.resource_id), window)
    Window.overlaps?(allocation.window, bounds)
  end

  defp candidate?(_resource, %Selector{mode: :inventory}), do: true

  defp candidate?(resource, %Selector{capacity: capacity, selection: selection, hours: hours}) do
    resource.active and resource.capacity >= capacity and
      (selection == :all or Enum.any?(selection, fn {id, _} -> id == resource.id end)) and
      Hours.matches?(resource, hours)
  end

  defp selected_plans(plans, ids, :all) do
    plans
    |> Map.values()
    |> Enum.filter(&MapSet.member?(ids, &1.resource_id))
    |> Enum.group_by(& &1.resource_id)
  end

  defp selected_plans(plans, ids, pairs) do
    selected_plans(Map.take(plans, pairs), ids, :all)
  end

  defp active_allocations(state, ids, window) do
    state.allocations
    |> Map.values()
    |> Enum.filter(fn allocation ->
      MapSet.member?(ids, allocation.resource_id) and
        Allocation.active?(allocation, DateTime.utc_now()) and
        overlaps_slice?(allocation, state.resources, window)
    end)
    |> Enum.group_by(& &1.resource_id)
  end

  defp find_block(state, id) do
    case state.allocations[id] do
      %Allocation{booking_id: nil} = block -> block
      _ -> nil
    end
  end
end
