defmodule Reservo.Command do
  @moduledoc false

  alias Reservo.{Booking, Engine, Event, Events}
  alias Reservo.Storage.{ChangeSet, Receipt}

  @attempts 12
  @max_retry_delay_ms 24

  def run(%Engine{storage: {adapter, store}} = engine, action, args, build)
      when is_map(args) do
    caller = Map.get(args, :caller_id, "default")
    command = Map.get_lazy(args, :command_id, &id/0)
    now = Map.get_lazy(args, :now, &DateTime.utc_now/0)

    if valid_id?(caller) and valid_id?(command) and is_struct(now, DateTime) do
      payload = Map.drop(args, [:caller_id, :command_id, :now])

      fingerprint =
        :crypto.hash(:sha256, :erlang.term_to_binary({action, payload}, [:deterministic]))

      key = {:command, caller, command}
      in_transaction? = Engine.in_transaction?(engine)
      deferred = engine.dispatch == :deferred or in_transaction?
      # Retrying cannot free an explicitly requested resource ID.
      fixed_id? = action == :register_resource and not is_nil(Map.get(args, :id))
      attempts = if in_transaction? or fixed_id?, do: 1, else: @attempts

      attempt = fn -> execute(adapter, store, key, fingerprint, now, build) end

      :telemetry.span([:reservo, :command], %{operation: action, adapter: adapter}, fn ->
        result = run_attempt(engine, attempt, attempts, nil) |> registration_error(fixed_id?)
        publish(engine, result, deferred)
        {result, %{status: elem(result, 0), operation: action, adapter: adapter}}
      end)
    else
      {:error, :invalid_command}
    end
  end

  defp registration_error({:error, :stale_revision}, true), do: {:error, :already_exists}
  defp registration_error(result, _), do: result

  def id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  def valid_id?(id) when is_binary(id) and byte_size(id) in 1..255,
    do: String.valid?(id) and :binary.match(id, <<0>>) == :nomatch

  def valid_id?(_), do: false

  # Only repeated conflicts queue locally. Never hold the lock while sleeping,
  # notifying subscribers or waiting for the host to finish a transaction.
  defp run_attempt(%Engine{storage: {adapter, _}} = engine, attempt, attempts, lock) do
    result = if lock, do: Registry.lock(Reservo.Registry, lock, attempt), else: attempt.()

    case result do
      {:stale, expected} when attempts > 1 ->
        pause_before_retry(adapter, attempts)
        next_lock = if attempts < @attempts, do: {engine.id, Enum.sort(Map.keys(expected))}
        run_attempt(engine, attempt, attempts - 1, next_lock)

      {:stale, _} ->
        {:error, :stale_revision}

      response ->
        response
    end
  end

  defp execute(adapter, store, key, fingerprint, now, build) do
    prepared =
      adapter.snapshot(store, fn reader ->
        case adapter.fetch(reader, key) do
          {:ok, receipt} -> compare_receipt(receipt, fingerprint)
          {:error, :not_found} -> prepare(adapter, reader, key, fingerprint, now, build)
          error -> error
        end
      end)

    with {:ok, %ChangeSet{} = changes} <- prepared do
      case adapter.commit(store, changes) do
        {:error, :stale_revision} -> {:stale, changes.expected}
        {:error, :commit_unknown} -> recover(adapter, store, key, fingerprint)
        response -> response
      end
    end
  end

  defp pause_before_retry(adapter, attempts) do
    # Spread competing writers so they can observe different committed revisions.
    retry = @attempts - attempts
    ceiling = min(3 * Integer.pow(2, retry), @max_retry_delay_ms)
    delay = :rand.uniform(ceiling)

    :telemetry.execute(
      [:reservo, :command, :retry],
      %{delay_ms: delay},
      %{adapter: adapter, reason: :stale_revision}
    )

    Process.sleep(delay)
  end

  defp prepare(adapter, reader, {:command, caller, command}, fingerprint, now, build) do
    with {:ok, result, operations, expected, effects, type} <- build.(adapter, reader, now) do
      revisions =
        Map.new(expected, fn
          {id, :absent} -> {id, 1}
          {id, current} -> {id, current + 1}
        end)

      receipt = %Receipt{
        caller_id: caller,
        command_id: command,
        fingerprint: fingerprint,
        result: result,
        revisions: revisions,
        events: [new_event(type, result, revisions, effects, now)]
      }

      {:ok,
       %ChangeSet{
         caller_id: caller,
         command_id: command,
         fingerprint: fingerprint,
         expected: expected,
         operations: operations,
         receipt: receipt
       }}
    end
  end

  defp new_event(type, result, revisions, effects, now) do
    changes =
      for {resource_id, revision} <- Enum.sort(revisions) do
        %{
          resource_id: resource_id,
          revision: revision,
          effect: Map.get(effects, resource_id, :updated)
        }
      end

    event = %Event{id: id(), type: type, occurred_at: now, changes: changes}

    case result do
      %Booking{id: booking_id, version: version} ->
        %{event | booking_id: booking_id, booking_version: version}

      _ ->
        event
    end
  end

  defp compare_receipt(%Receipt{fingerprint: fingerprint} = receipt, fingerprint),
    do: {:ok, %{receipt | replayed?: true}}

  defp compare_receipt(%Receipt{}, _), do: {:error, :idempotency_conflict}

  defp recover(adapter, store, key, fingerprint) do
    case adapter.snapshot(store, &adapter.fetch(&1, key)) do
      {:ok, receipt} -> compare_receipt(receipt, fingerprint)
      _ -> {:error, :commit_unknown}
    end
  end

  defp publish(engine, {:ok, %Receipt{replayed?: false, events: events}}, false) do
    Enum.each(events, &Events.dispatch(engine, &1))
  end

  defp publish(_, _, _), do: :ok
end
