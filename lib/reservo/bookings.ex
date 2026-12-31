defmodule Reservo.Bookings do
  @moduledoc false
  alias Reservo.{Allocation, Availability, Booking, Catalog, Command, Pricing, RatePlan, Window}
  alias Reservo.Storage.Slice
  alias Reservo.Window.Request

  @change_fields [
    :window,
    :resource_id,
    :party_size,
    :extras,
    :rate_plan_id,
    :rate_plan_version,
    :agreed_total
  ]

  def confirm(engine, attrs) do
    with {:ok, attrs} <- booking_input(attrs) do
      Command.run(engine, :confirm, attrs, &build_confirmation(&1, &2, &3, attrs, nil))
    end
  end

  def hold(engine, %{expires_at: %DateTime{}} = attrs) do
    with {:ok, attrs} <- booking_input(attrs) do
      Command.run(engine, :hold, attrs, &build_confirmation(&1, &2, &3, attrs, attrs.expires_at))
    end
  end

  def hold(_, _), do: {:error, :invalid_expiry}

  def confirm_hold(engine, id, version, opts) do
    with :ok <- validate_reference(id, version) do
      args = Map.merge(opts, %{booking_id: id, booking_version: version})
      Command.run(engine, :confirm_hold, args, &convert_hold(&1, &2, &3, args))
    end
  end

  defp convert_hold(adapter, reader, now, %{booking_id: id, booking_version: version} = args) do
    with {:ok, held, origin, released} <- existing(adapter, reader, id, version, now, [:held]),
         :ok <- accept_total(held.quote.total, args[:expected_total]) do
      allocation = %{released | id: Command.id(), expires_at: nil, released_at: nil}

      booking = %{
        held
        | status: :confirmed,
          allocation_id: allocation.id,
          expires_at: nil,
          version: version + 1
      }

      ops = [{:release, released}, {:put_booking, booking}, {:allocate, allocation}]

      {:ok, booking, ops, %{held.resource_id => origin.resource.revision},
       %{held.resource_id => :allocated}, :booking_confirmed}
    end
  end

  def reschedule(engine, id, version, attrs) when is_map(attrs) do
    with :ok <- validate_reference(id, version),
         :ok <- validate_change(attrs),
         {:ok, attrs} <- normalize_change(attrs) do
      command = Map.merge(attrs, %{booking_id: id, booking_version: version})
      Command.run(engine, :reschedule, command, &build_move(&1, &2, &3, command))
    end
  end

  def reschedule(_, _, _, _), do: {:error, :invalid_booking}

  def cancel(engine, id, version, opts) do
    with :ok <- validate_reference(id, version) do
      args = Map.merge(opts, %{booking_id: id, booking_version: version})
      Command.run(engine, :cancel, args, &build_cancellation(&1, &2, &3, args))
    end
  end

  defp normalize_change(%{window: input} = attrs) do
    with {:ok, window} <- Request.cast(input), do: {:ok, %{attrs | window: window}}
  end

  defp normalize_change(attrs), do: {:ok, attrs}

  defp validate_change(attrs) do
    if Enum.any?(@change_fields, &Map.has_key?(attrs, &1)),
      do: :ok,
      else: {:error, :invalid_booking}
  end

  defp validate_reference(id, version) do
    if Command.valid_id?(id) and is_integer(version) and version > 0,
      do: :ok,
      else: {:error, :invalid_booking}
  end

  defp build_confirmation(adapter, reader, now, attrs, expiry) do
    with {:ok, target, attrs} <- target_bundle(adapter, reader, attrs),
         :ok <- valid_expiry(expiry, attrs.window.from),
         {:ok, booking, allocation} <- prepare(target, attrs, Command.id(), 1, now, nil) do
      {booking, type} =
        if expiry,
          do: {%{booking | status: :held, expires_at: expiry}, :booking_held},
          else: {booking, :booking_confirmed}

      ops = [{:put_booking, booking}, {:allocate, %{allocation | expires_at: expiry}}]
      id = booking.resource_id
      {:ok, booking, ops, %{id => target.resource.revision}, %{id => :allocated}, type}
    end
  end

  defp valid_expiry(nil, _), do: :ok

  defp valid_expiry(expiry, first) do
    if DateTime.after?(expiry, DateTime.utc_now()) and not DateTime.after?(expiry, first),
      do: :ok,
      else: {:error, :invalid_expiry}
  end

  defp build_move(adapter, reader, now, %{booking_id: id, booking_version: version} = input) do
    with {:ok, previous, origin, released} <-
           existing(adapter, reader, id, version, now, [:confirmed]),
         {:ok, attrs} <- reschedule_input(previous, input),
         {:ok, target, attrs} <- target_bundle(adapter, reader, attrs, previous.allocation_id),
         {:ok, booking, ops} <- change_booking(previous, released, target, attrs, now) do
      revisions = %{
        origin.resource.id => origin.resource.revision,
        target.resource.id => target.resource.revision
      }

      effects =
        if length(ops) == 1,
          do: %{},
          else: move_effects(previous.resource_id, booking.resource_id)

      {:ok, booking, ops, revisions, effects, :booking_rescheduled}
    end
  end

  defp change_booking(previous, released, target, attrs, now) do
    same_resource = previous.resource_id == attrs.resource_id
    same_window = same_window?(previous.window, attrs.window)
    transfer = Map.get(attrs, :operator_transfer, false)

    cond do
      not valid_transfer?(transfer, same_resource, same_window, previous.window, now) ->
        {:error, :invalid_transfer}

      same_resource and same_window ->
        revise_terms(previous, target, attrs)

      true ->
        start = if transfer, do: previous.window.from, else: original_start(previous, attrs, now)

        with {:ok, booking, allocation} <-
               prepare(target, attrs, previous.id, previous.version + 1, now, start) do
          {:ok, booking, [{:release, released}, {:put_booking, booking}, {:allocate, allocation}]}
        end
    end
  end

  defp valid_transfer?(false, _, _, _, _), do: true

  defp valid_transfer?(true, false, true, window, now),
    do: not DateTime.before?(now, window.from) and DateTime.before?(now, window.to)

  defp valid_transfer?(_, _, _, _, _), do: false

  defp same_window?(a, b),
    do: DateTime.compare(a.from, b.from) == :eq and DateTime.compare(a.to, b.to) == :eq

  # Keep the original allocation including the buffers agreed at confirmation.
  defp revise_terms(previous, target, attrs) do
    with :ok <- Availability.check_party(attrs.party_size, target.resource.capacity),
         {:ok, %{total: total} = quote, version} <- calculate_quote(target, attrs),
         :ok <- accept_total(total, Map.get(attrs, :expected_total)) do
      updated = %{
        previous
        | version: previous.version + 1,
          party_size: attrs.party_size,
          selected_extras: attrs.extras,
          rate_plan_id: attrs.rate_plan_id,
          rate_plan_version: version,
          quote: quote
      }

      {:ok, updated, [{:put_booking, updated}]}
    end
  end

  defp build_cancellation(adapter, reader, now, %{booking_id: id, booking_version: version}) do
    with {:ok, previous, origin, released} <-
           existing(adapter, reader, id, version, now, [:confirmed, :held]) do
      cancelled = %{previous | status: :cancelled, version: version + 1}
      rid = previous.resource_id

      {:ok, cancelled, [{:release, released}, {:put_booking, cancelled}],
       %{rid => origin.resource.revision}, %{rid => :released}, :booking_cancelled}
    end
  end

  def estimate(adapter, reader, attrs, now) do
    with {:ok, attrs} <- booking_input(attrs),
         {:ok, target, attrs} <- target_bundle(adapter, reader, attrs),
         {:ok, occupied} <-
           Availability.check(
             target.resource,
             attrs.window,
             target.allocations,
             attrs.party_size,
             now
           ),
         {:ok, quote, version} <- calculate_quote(target, attrs) do
      {:ok,
       %{
         quote: quote,
         window: attrs.window,
         occupied: occupied,
         rate_plan_version: version,
         revision: target.resource.revision
       }}
    end
  end

  defp existing(adapter, reader, id, version, now, allowed) do
    with {:ok, booking} <- adapter.fetch(reader, {:booking, id}),
         :ok <- expect_booking(Booking.current(booking, DateTime.utc_now()), version, allowed),
         {:ok, origin} <-
           Catalog.bundle(adapter, reader, booking.resource_id, %Slice{
             window: booking.window,
             selection: []
           }),
         %Allocation{} = allocation <-
           Enum.find(origin.allocations, &(&1.id == booking.allocation_id)) do
      {:ok, booking, origin, %{allocation | released_at: now}}
    else
      nil -> {:error, :unavailable}
      error -> error
    end
  end

  defp expect_booking(%Booking{version: actual}, expected, _) when actual != expected,
    do: {:error, :stale_version}

  defp expect_booking(%Booking{status: :expired}, _, _), do: {:error, :hold_expired}

  defp expect_booking(%Booking{status: status}, _, allowed) do
    if status in allowed, do: :ok, else: {:error, :invalid_transition}
  end

  defp target_bundle(adapter, reader, attrs, except_id \\ nil) do
    id = attrs.resource_id
    plan_id = Map.get(attrs, :rate_plan_id)
    selection = if plan_id, do: [{id, plan_id}], else: []

    slice = %Slice{window: Request.bounds(attrs.window), selection: selection}

    with {:ok, bundle} <- Catalog.bundle(adapter, reader, id, slice),
         {:ok, window} <- Request.resolve(attrs.window, bundle.resource) do
      allocations = Enum.reject(bundle.allocations, &(&1.id == except_id))
      {:ok, %{bundle | allocations: allocations}, %{attrs | window: window}}
    end
  end

  defp original_start(%Booking{resource_id: id} = previous, %{resource_id: id} = attrs, now) do
    if DateTime.after?(previous.window.to, now) and DateTime.after?(attrs.window.to, now),
      do: previous.window.from
  end

  defp original_start(_, _, _), do: nil

  defp prepare(bundle, attrs, id, version, now, start) do
    # In a mid-rental transfer only the remaining interval needs to be free.
    sold =
      if attrs[:operator_transfer] == true and version > 1,
        do: %Window{from: now, to: attrs.window.to},
        else: attrs.window

    with {:ok, occupied} <-
           Availability.check(
             bundle.resource,
             attrs.window,
             bundle.allocations,
             attrs.party_size,
             now,
             occupancy: sold,
             original_start: start
           ),
         {:ok, %{total: total} = quote, rate_version} <- calculate_quote(bundle, attrs),
         :ok <- accept_total(total, Map.get(attrs, :expected_total)) do
      allocation = %Allocation{
        id: Command.id(),
        resource_id: attrs.resource_id,
        booking_id: id,
        window: occupied
      }

      booking = %Booking{
        id: id,
        resource_id: attrs.resource_id,
        version: version,
        status: :confirmed,
        window: attrs.window,
        allocation_id: allocation.id,
        party_size: attrs.party_size,
        rate_plan_id: Map.get(attrs, :rate_plan_id),
        selected_extras: Map.get(attrs, :extras, []),
        rate_plan_version: rate_version,
        quote: quote
      }

      {:ok, booking, allocation}
    end
  end

  defp calculate_quote(_bundle, %{agreed_total: total}) do
    if valid_total?(total) do
      total = Map.take(total, [:amount, :currency])

      {:ok,
       %{
         currency: total.currency,
         rate_plan_id: nil,
         rate_plan_version: nil,
         total: total,
         lines: [%{kind: :agreed, amount: total.amount}],
         missing: []
       }, nil}
    else
      {:error, :invalid_price}
    end
  end

  defp calculate_quote(bundle, %{rate_plan_id: id} = attrs) when is_binary(id) do
    with %{} = plan <- Catalog.find_rate(bundle, id),
         :ok <- expect_rate(plan.version, Map.get(attrs, :rate_plan_version)),
         {:ok, quote} <-
           Pricing.quote(plan, bundle.resource, attrs.window, attrs.party_size,
             extras: Map.get(attrs, :extras, [])
           ) do
      {:ok, quote, plan.version}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp calculate_quote(_, _), do: {:error, :quote_required}

  defp expect_rate(_, nil), do: :ok
  defp expect_rate(version, version), do: :ok
  defp expect_rate(_, _), do: {:error, :price_changed}

  defp accept_total(nil, _), do: {:error, :quote_required}
  defp accept_total(_, nil), do: :ok
  defp accept_total(total, total), do: :ok
  defp accept_total(_, _), do: {:error, :price_changed}

  defp valid_total?(%{amount: amount, currency: currency})
       when is_integer(amount) and amount >= 0 and is_binary(currency),
       do: byte_size(currency) == 3 and currency =~ ~r/^[A-Z]{3}$/

  defp valid_total?(_), do: false

  defp booking_input(%{resource_id: id, window: window, party_size: size} = attrs)
       when is_integer(size) and size > 0 do
    with true <- Command.valid_id?(id),
         true <- is_nil(Map.get(attrs, :rate_plan_id)) or Command.valid_id?(attrs.rate_plan_id),
         false <- Map.has_key?(attrs, :agreed_total) and is_binary(Map.get(attrs, :rate_plan_id)),
         :ok <- validate_extras(Map.get(attrs, :extras, [])),
         {:ok, window} <- Request.cast(window) do
      {:ok, %{attrs | window: window}}
    else
      boolean when is_boolean(boolean) -> {:error, :invalid_booking}
      error -> error
    end
  end

  defp booking_input(_), do: {:error, :invalid_booking}

  defp validate_extras(ids) do
    if is_list(ids) and Enum.all?(ids, &RatePlan.valid_extra_id?/1),
      do: :ok,
      else: {:error, :invalid_extras}
  end

  defp reschedule_input(previous, attrs) do
    defaults = %{
      window: previous.window,
      resource_id: previous.resource_id,
      rate_plan_id: if(Map.has_key?(attrs, :agreed_total), do: nil, else: previous.rate_plan_id),
      party_size: previous.party_size,
      extras: Map.get(previous, :selected_extras, [])
    }

    # Keep the agreed price of a manually priced order unless the host supplies new terms.
    defaults =
      if is_nil(previous.rate_plan_id) and not Map.has_key?(attrs, :rate_plan_id),
        do: Map.put(defaults, :agreed_total, previous.quote.total),
        else: defaults

    defaults |> Map.merge(attrs) |> booking_input()
  end

  defp move_effects(id, id), do: %{id => :moved}
  defp move_effects(old, new), do: %{old => :released, new => :allocated}
end
