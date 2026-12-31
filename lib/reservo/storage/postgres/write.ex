if Code.ensure_loaded?(Ecto.Adapters.SQL) and Code.ensure_loaded?(Postgrex) do
  defmodule Reservo.Storage.Postgres.Write do
    @moduledoc false

    alias Reservo.{Allocation, Booking, RatePlan, Resource}
    alias Reservo.Search.Hours
    alias Reservo.Storage.{ChangeSet, Receipt}
    alias Reservo.Storage.Postgres.{Connection, Payload, Read}

    def commit(connection, %ChangeSet{receipt: %Receipt{}} = changes) do
      with :ok <- validate_changes(changes),
           {:ok, claimed?} <- claim(connection, changes) do
        apply_claim(connection, changes, claimed?)
      end
    end

    def commit(_, _), do: {:error, :invalid_query}

    defp apply_claim(connection, changes, true) do
      with :ok <- update_resources(connection, changes),
           :ok <- write_operations(connection, changes.operations) do
        {:ok, changes.receipt}
      end
    end

    defp apply_claim(connection, changes, false), do: replay(connection, changes)

    defp validate_changes(changes) do
      receipt = changes.receipt

      with true <-
             {changes.caller_id, changes.command_id, changes.fingerprint} ==
               {receipt.caller_id, receipt.command_id, receipt.fingerprint},
           false <- receipt.replayed?,
           true <- is_map(changes.expected) and map_size(changes.expected) > 0,
           true <- is_list(changes.operations) and changes.operations != [],
           true <- valid_revisions?(changes.expected, receipt.revisions),
           true <- valid_operations?(changes.operations, changes.expected, receipt.revisions) do
        :ok
      else
        _ -> {:error, :invalid_query}
      end
    end

    defp valid_revisions?(expected, revisions) when is_map(revisions) do
      map_size(expected) == map_size(revisions) and
        Enum.all?(expected, fn
          {id, :absent} ->
            revisions[id] == 1

          {id, revision} when is_integer(revision) and revision > 0 ->
            revisions[id] == revision + 1

          _ ->
            false
        end)
    end

    defp valid_revisions?(_, _), do: false

    defp valid_operations?(operations, expected, revisions) do
      touched =
        Enum.map(operations, fn
          {:put_resource, %Resource{id: id, revision: revision}} ->
            if revisions[id] == revision, do: id

          {:append_rate_plan, %RatePlan{resource_id: id}} ->
            id

          {:put_booking, %Booking{resource_id: id}} ->
            id

          {:allocate, %Allocation{resource_id: id, released_at: nil}} ->
            id

          {:release, %Allocation{resource_id: id, released_at: %DateTime{}}} ->
            id

          _ ->
            nil
        end)

      resources = for {:put_resource, %Resource{id: id}} <- operations, do: id

      not Enum.member?(touched, nil) and
        MapSet.new(touched) == MapSet.new(Map.keys(expected)) and
        Enum.uniq(resources) == resources and
        Enum.all?(expected, fn
          {id, :absent} -> id in resources
          _ -> true
        end)
    end

    defp claim(connection, %ChangeSet{receipt: receipt} = changes) do
      table = Connection.table(connection, :commands)

      statement = """
      INSERT INTO #{table} (caller_id, command_id, fingerprint, receipt) VALUES ($1, $2, $3, $4)
      ON CONFLICT (caller_id, command_id) DO NOTHING
      """

      with {:ok, %{num_rows: count}} <-
             Connection.query(connection, statement, [
               changes.caller_id,
               changes.command_id,
               changes.fingerprint,
               Payload.encode(receipt)
             ]) do
        {:ok, count == 1}
      end
    end

    defp replay(connection, %ChangeSet{fingerprint: fingerprint} = changes) do
      case Read.command(connection, changes.caller_id, changes.command_id) do
        {:ok, %Receipt{fingerprint: ^fingerprint} = receipt} ->
          {:ok, %{receipt | replayed?: true}}

        {:ok, _mismatch} ->
          {:error, :idempotency_conflict}

        {:error, _} = error ->
          error
      end
    end

    defp update_resources(connection, changes) do
      data =
        Map.new(
          for {:put_resource, %Resource{} = resource} <- changes.operations,
              do: {resource.id, resource}
        )

      changes.expected
      |> Enum.sort()
      |> each_write(fn {id, expected} ->
        update_resource(
          connection,
          id,
          expected,
          changes.receipt.revisions[id],
          Map.get(data, id)
        )
      end)
    end

    defp update_resource(connection, id, :absent, revision, %Resource{} = resource) do
      table = Connection.table(connection, :resources)

      statement = """
      INSERT INTO #{table} (id, revision, active, capacity, preparation_seconds, turnaround_seconds, attributes, payload,
        schedule_zone, check_in_us, check_out_us)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
      ON CONFLICT (id) DO NOTHING
      """

      write_one(connection, statement, [id, revision | resource_columns(resource)])
    end

    defp update_resource(connection, id, expected, revision, %Resource{} = resource) do
      table = Connection.table(connection, :resources)

      statement = """
      UPDATE #{table} SET revision = $3, active = $4, capacity = $5,
        preparation_seconds = $6, turnaround_seconds = $7, attributes = $8, payload = $9,
        schedule_zone = $10, check_in_us = $11, check_out_us = $12
      WHERE id = $1 AND revision = $2
      """

      write_one(connection, statement, [id, expected, revision | resource_columns(resource)])
    end

    defp update_resource(connection, id, expected, revision, nil) do
      table = Connection.table(connection, :resources)

      write_one(connection, "UPDATE #{table} SET revision = $3 WHERE id = $1 AND revision = $2", [
        id,
        expected,
        revision
      ])
    end

    defp resource_columns(resource) do
      hours = Hours.columns(resource)

      [
        resource.active,
        resource.capacity,
        Map.get(resource.rules, :preparation_seconds, 0),
        Map.get(resource.rules, :turnaround_seconds, 0),
        resource.attributes,
        Payload.encode(resource),
        hours.schedule_zone,
        hours.check_in_us,
        hours.check_out_us
      ]
    end

    defp write_operations(connection, operations) do
      each_write(operations, &apply_operation(connection, &1))
    end

    defp apply_operation(_connection, {:put_resource, _}), do: :ok

    defp apply_operation(connection, {:append_rate_plan, plan}) do
      table = Connection.table(connection, :rate_plans)

      statement = """
      INSERT INTO #{table} (resource_id, id, version, attributes, payload)
      SELECT $1, $2, $3, $4::jsonb, $5 WHERE $3::bigint = 1 + COALESCE((
        SELECT MAX(version) FROM #{table} WHERE resource_id = $1 AND id = $2
      ), 0)
      ON CONFLICT (resource_id, id, version) DO NOTHING
      """

      write_one(connection, statement, [
        plan.resource_id,
        plan.id,
        plan.version,
        plan.attributes,
        Payload.encode(plan)
      ])
    end

    defp apply_operation(connection, {:put_booking, booking}) do
      table = Connection.table(connection, :bookings)

      statement = """
      INSERT INTO #{table} (id, version, resource_id, payload, starts_at, ends_at)
      SELECT $1, $2, $3, $4, $5, $6 WHERE $2::bigint = 1 + COALESCE((
        SELECT MAX(version) FROM #{table} WHERE id = $1
      ), 0)
      ON CONFLICT (id, version) DO NOTHING
      """

      write_one(connection, statement, [
        booking.id,
        booking.version,
        booking.resource_id,
        Payload.encode(booking),
        booking.window.from,
        booking.window.to
      ])
    end

    defp apply_operation(connection, {:allocate, allocation}) do
      table = Connection.table(connection, :allocations)

      statement = """
      WITH expired AS (
        UPDATE #{table} SET released_at = expires_at
        WHERE resource_id = $2 AND released_at IS NULL AND expires_at <= statement_timestamp()
        RETURNING id
      )
      INSERT INTO #{table} (id, resource_id, booking_id, occupied, expires_at)
      SELECT $1, $2, $3, tstzrange($4::timestamptz, $5::timestamptz, '[)'), $6::timestamptz
      FROM (SELECT count(*) FROM expired) AS reclaimed
      WHERE $6::timestamptz IS NULL OR $6 > clock_timestamp()
      ON CONFLICT (id) DO NOTHING
      """

      write_one(connection, statement, [
        allocation.id,
        allocation.resource_id,
        allocation.booking_id,
        allocation.window.from,
        allocation.window.to,
        allocation.expires_at &&
          DateTime.from_unix!(DateTime.to_unix(allocation.expires_at, :microsecond), :microsecond)
      ])
    end

    defp apply_operation(connection, {:release, allocation}) do
      table = Connection.table(connection, :allocations)

      statement = """
      UPDATE #{table} SET released_at = $4::timestamptz
      WHERE id = $1 AND resource_id = $2 AND booking_id IS NOT DISTINCT FROM $3::text
        AND released_at IS NULL AND (expires_at IS NULL OR expires_at > clock_timestamp())
      """

      write_one(connection, statement, [
        allocation.id,
        allocation.resource_id,
        allocation.booking_id,
        allocation.released_at
        |> DateTime.to_unix(:microsecond)
        |> DateTime.from_unix!(:microsecond)
      ])
    end

    defp write_one(connection, sql, params) do
      case Connection.query(connection, sql, params) do
        {:ok, %{num_rows: 1}} -> :ok
        {:ok, %{num_rows: 0}} -> {:error, :stale_revision}
        {:error, _} = error -> error
      end
    end

    defp each_write(items, fun) do
      Enum.reduce_while(items, :ok, fn item, :ok ->
        case fun.(item) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end
end
