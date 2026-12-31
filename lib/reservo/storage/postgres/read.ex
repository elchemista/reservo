if Code.ensure_loaded?(Ecto.Adapters.SQL) and Code.ensure_loaded?(Postgrex) do
  defmodule Reservo.Storage.Postgres.Read do
    @moduledoc false

    alias Reservo.{Allocation, Booking, RatePlan, Resource, Window}
    alias Reservo.Search.Hours
    alias Reservo.Storage.{Batch, Bundle, Page, Receipt, Selector, Slice}
    alias Reservo.Storage.Postgres.{Connection, Payload}

    alias Reservo.Window.Request

    @allocation_columns "a.id, a.resource_id, a.booking_id, lower(a.occupied), upper(a.occupied), a.released_at, a.expires_at"

    def fetch(_, {_, id}) when not is_binary(id), do: {:error, :invalid_query}
    def fetch(_, {:bookings, id, _}) when not is_binary(id), do: {:error, :invalid_query}

    def fetch(_, {:command, caller, id}) when not is_binary(id) or not is_binary(caller),
      do: {:error, :invalid_query}

    def fetch(connection, {:resource, id}) do
      table = Connection.table(connection, :resources)

      with {:ok, [payload, revision]} <-
             one(connection, "SELECT payload, revision FROM #{table} WHERE id = $1", [id]),
           {:ok, resource} <- Payload.decode(payload, Resource) do
        {:ok, %{resource | revision: revision}}
      end
    end

    def fetch(connection, {:booking, id}) do
      table = Connection.table(connection, :bookings)

      statement = "SELECT payload FROM #{table} WHERE id = $1 ORDER BY version DESC LIMIT 1"

      with {:ok, [payload]} <- one(connection, statement, [id]) do
        Payload.decode(payload, Booking)
      end
    end

    def fetch(connection, {:bookings, id, %Window{} = window}) do
      table = Connection.table(connection, :bookings)

      sql = """
      SELECT b.payload FROM #{table} AS b
      WHERE b.resource_id = $1 AND NOT EXISTS (
        SELECT 1 FROM #{table} newer WHERE newer.id = b.id AND newer.version > b.version
      )
      AND b.starts_at < $3 AND b.ends_at > $2
      """

      with {:ok, %{rows: rows}} <- Connection.query(connection, sql, [id, window.from, window.to]) do
        Payload.decode(rows, Booking, fn [data] -> {data, & &1} end)
      end
    end

    def fetch(connection, {:block, id}) do
      table = Connection.table(connection, :allocations)

      statement = """
      SELECT #{@allocation_columns} FROM #{table} AS a
      WHERE a.id = $1 AND a.booking_id IS NULL
      """

      with {:ok, row} <- one(connection, statement, [id]) do
        {:ok, allocation(row)}
      end
    end

    def fetch(connection, {:command, caller_id, command_id}) do
      command(connection, caller_id, command_id)
    end

    def fetch(_, _), do: {:error, :invalid_query}

    def command(connection, caller_id, command_id) do
      table = Connection.table(connection, :commands)
      statement = "SELECT receipt FROM #{table} WHERE caller_id = $1 AND command_id = $2"

      with {:ok, [payload]} <- one(connection, statement, [caller_id, command_id]) do
        Payload.decode(payload, Receipt)
      end
    end

    def scan(
          connection,
          token,
          %Selector{mode: mode, capacity: capacity} = selector,
          %Page{limit: limit} = page
        )
        when mode in [:inventory, :search] and capacity in 1..2_147_483_647 and
               is_integer(limit) and limit > 0 do
      with {:ok, after_id} <- after_id(page.cursor, token, selector),
           {:ok, selected} <- selection(selector.selection),
           {:ok, predicates} <- encode_filters(selector.filters) do
        limit = min(limit, 1_000)

        with {:ok, %{rows: rows}} <-
               candidates(connection, selector, after_id, selected, predicates, limit + 1) do
          {:ok, batch(rows, limit, token, selector)}
        end
      end
    end

    def scan(_, _, _, _), do: {:error, :invalid_query}

    def load(_connection, [], %Slice{}), do: {:ok, []}

    def load(connection, ids, %Slice{} = slice) when is_list(ids) do
      ids = Enum.uniq(ids)

      with :ok <- validate_ids(ids),
           {:ok, selected} <- selection(slice.selection),
           {:ok, resources} <- resources(connection, ids),
           {:ok, plans} <- rate_plans(connection, ids, selected),
           {:ok, appointments} <- allocations(connection, ids, slice) do
        bundles =
          Enum.map(resources, fn resource ->
            %Bundle{
              resource: resource,
              rate_plans: Map.get(plans, resource.id, []),
              allocations: Map.get(appointments, resource.id, [])
            }
          end)

        {:ok, bundles}
      end
    end

    def load(_, _, _), do: {:error, :invalid_query}

    defp validate_ids(ids) do
      if Enum.all?(ids, &Reservo.Command.valid_id?/1), do: :ok, else: {:error, :invalid_query}
    end

    defp after_id(nil, _token, _selector), do: {:ok, nil}
    defp after_id({token, selector, id}, token, selector) when is_binary(id), do: {:ok, id}
    defp after_id(_, _, _), do: {:error, :invalid_cursor}

    defp selection(:all), do: {:ok, {nil, nil}}

    defp selection(pairs) when is_list(pairs) do
      if Enum.all?(pairs, fn
           {resource_id, plan_id} when is_binary(resource_id) and is_binary(plan_id) -> true
           _ -> false
         end) do
        {:ok, Enum.unzip(pairs)}
      else
        {:error, :invalid_query}
      end
    end

    defp selection(_), do: {:error, :invalid_query}

    defp candidates(connection, %Selector{mode: :inventory}, after_id, _, _, limit) do
      table = Connection.table(connection, :resources)

      statement = """
      SELECT id, revision FROM #{table} WHERE id > COALESCE($1::text, ''::text)
      ORDER BY id LIMIT $2::integer
      """

      Connection.query(connection, statement, [after_id, limit])
    end

    defp candidates(_connection, %Selector{mode: :search}, _, {[], []}, _, _),
      do: {:ok, %{rows: []}}

    defp candidates(connection, selector, after_id, {ids, plans}, predicates, limit) do
      {hour_clause, hour_args} = hour_predicate(selector.hours)
      table = Connection.table(connection, :resources)
      rate_plans = Connection.table(connection, :rate_plans)

      statement = """
      SELECT r.id, r.revision FROM #{table} AS r
      WHERE r.id > COALESCE($1::text, ''::text)
        AND r.active AND r.capacity >= $2::integer
        #{hour_clause}
        AND ($3::text[] IS NULL OR r.id = ANY($3))
        AND EXISTS (
          SELECT 1 FROM LATERAL (
            SELECT DISTINCT ON (p.id) p.attributes
            FROM #{rate_plans} AS p
            WHERE p.resource_id = r.id AND (
              $3::text[] IS NULL OR (p.resource_id, p.id) IN (
                SELECT * FROM unnest($3::text[], $4::text[])
              )
            )
            ORDER BY p.id, p.version DESC
          ) AS plan
          WHERE NOT EXISTS (
            SELECT 1 FROM jsonb_array_elements($5::jsonb) AS predicate
            CROSS JOIN LATERAL (
              SELECT (r.attributes || plan.attributes) -> (predicate ->> 'field') AS value
            ) AS actual
            WHERE NOT COALESCE(
              CASE predicate ->> 'operator'
                WHEN 'eq' THEN actual.value = (predicate -> 'value')
                WHEN 'in' THEN (predicate -> 'value') @> jsonb_build_array(actual.value)
                WHEN 'contains_all' THEN jsonb_typeof(actual.value) = 'array' AND actual.value @> (predicate -> 'value')
                WHEN 'between' THEN jsonb_typeof(actual.value) = 'number' AND actual.value BETWEEN (predicate -> 'value' -> 0) AND (predicate -> 'value' -> 1)
                WHEN 'contains_any' THEN jsonb_typeof(actual.value) = 'array' AND actual.value ?| ARRAY(SELECT jsonb_array_elements_text(predicate -> 'value'))
                WHEN 'gte' THEN jsonb_typeof(actual.value) = 'number' AND actual.value >= (predicate -> 'value')
                WHEN 'lte' THEN jsonb_typeof(actual.value) = 'number' AND actual.value <= (predicate -> 'value')
              END,
              false
            )
          )
        )
      ORDER BY r.id
      LIMIT $6::integer
      """

      Connection.query(connection, statement, [
        after_id,
        selector.capacity,
        ids,
        plans,
        predicates,
        limit | hour_args
      ])
    end

    defp hour_predicate(nil), do: {"", []}
    defp hour_predicate(%Request{check_in_time: nil, check_out_time: nil}), do: {"", []}

    defp hour_predicate(%Request{check_in_time: nil, check_out_time: finish}) do
      {"AND r.check_out_us && ARRAY[-1, $7::bigint]", [Hours.value(finish)]}
    end

    defp hour_predicate(%Request{check_in_time: start, check_out_time: nil}) do
      {"AND r.check_in_us && ARRAY[-1, $7::bigint]", [Hours.value(start)]}
    end

    defp hour_predicate(%Request{check_in_time: start, check_out_time: finish}) do
      {"AND r.check_in_us && ARRAY[-1, $7::bigint] AND r.check_out_us && ARRAY[-1, $8::bigint]",
       [Hours.value(start), Hours.value(finish)]}
    end

    # A constant wildcard lets PostgreSQL estimate the free-time population
    # from array statistics and skip zone conversion on unconstrained rows.
    defp hour_predicate(%Window{from: first, to: last}) do
      sql = """
      AND (r.check_in_us @> ARRAY[-1::bigint] OR
        (EXTRACT(EPOCH FROM ($7::timestamptz AT TIME ZONE r.schedule_zone)::time) * 1000000)::bigint = ANY(r.check_in_us))
      AND (r.check_out_us @> ARRAY[-1::bigint] OR
        (EXTRACT(EPOCH FROM ($8::timestamptz AT TIME ZONE r.schedule_zone)::time) * 1000000)::bigint = ANY(r.check_out_us))
      """

      {sql, [first, last]}
    end

    defp encode_filters(filters) when is_map(filters) do
      Enum.reduce_while(filters, {:ok, []}, fn {field, filter}, {:ok, predicates} ->
        with true <- is_binary(field),
             {:ok, operator, value} <- encode_filter(filter) do
          {:cont, {:ok, [%{field: field, operator: operator, value: value} | predicates]}}
        else
          _ -> {:halt, {:error, :invalid_query}}
        end
      end)
    end

    defp encode_filters(_), do: {:error, :invalid_query}

    defp encode_filter({:between, low, high})
         when is_number(low) and is_number(high) and low <= high,
         do: {:ok, "between", [low, high]}

    defp encode_filter({op, tags}) when op in [:contains_all, :contains_any] do
      if tags != [] and Resource.valid_tags?(tags),
        do: {:ok, Atom.to_string(op), tags},
        else: :error
    end

    defp encode_filter({:in, values}) when is_list(values) do
      if Enum.all?(values, &Resource.valid_attribute_value?/1),
        do: {:ok, "in", values},
        else: :error
    end

    defp encode_filter({kind, value}) when kind in [:gte, :lte] and is_number(value),
      do: {:ok, Atom.to_string(kind), value}

    defp encode_filter({:eq, value}), do: encode_equality(value)
    defp encode_filter(value), do: encode_equality(value)

    defp encode_equality(value),
      do: if(Resource.valid_attribute_value?(value), do: {:ok, "eq", value}, else: :error)

    defp batch(rows, limit, token, selector) do
      {rows, extra} = Enum.split(rows, limit)
      entries = Enum.map(rows, fn [id, revision] -> {id, revision} end)
      cursor = if extra != [], do: {token, selector, elem(List.last(entries), 0)}
      %Batch{entries: entries, cursor: cursor}
    end

    defp resources(connection, ids) do
      table = Connection.table(connection, :resources)
      statement = "SELECT payload, revision FROM #{table} WHERE id = ANY($1::text[]) ORDER BY id"

      with {:ok, %{rows: rows}} <- Connection.query(connection, statement, [ids]),
           true <- length(rows) == length(ids) do
        Payload.decode(rows, Resource, fn [data, revision] ->
          {data, &%{&1 | revision: revision}}
        end)
      else
        false -> {:error, :not_found}
        error -> error
      end
    end

    defp rate_plans(_connection, _ids, {[], []}), do: {:ok, %{}}

    defp rate_plans(connection, ids, {selected_ids, selected_plans}) do
      table = Connection.table(connection, :rate_plans)

      statement = """
      SELECT DISTINCT ON (resource_id, id) payload FROM #{table}
      WHERE resource_id = ANY($1::text[]) AND (
        $2::text[] IS NULL OR (resource_id, id) IN (
          SELECT * FROM unnest($2::text[], $3::text[])
        )
      )
      ORDER BY resource_id, id, version DESC
      """

      with {:ok, %{rows: rows}} <-
             Connection.query(connection, statement, [ids, selected_ids, selected_plans]),
           {:ok, plans} <- Payload.decode(rows, RatePlan, fn [data] -> {data, & &1} end) do
        {:ok, Enum.group_by(plans, & &1.resource_id)}
      end
    end

    defp allocations(_connection, _ids, %Slice{allocations?: false}), do: {:ok, %{}}

    defp allocations(connection, ids, %Slice{window: window}) do
      table = Connection.table(connection, :allocations)
      resources = Connection.table(connection, :resources)
      {interval_sql, params} = allocation_interval(window, ids)

      statement = """
      SELECT #{@allocation_columns}
      FROM #{table} AS a JOIN #{resources} AS r ON r.id = a.resource_id
      WHERE a.resource_id = ANY($1::text[]) AND a.released_at IS NULL AND (a.expires_at IS NULL OR a.expires_at > statement_timestamp()) #{interval_sql}
      ORDER BY a.resource_id, lower(a.occupied), a.id
      """

      with {:ok, %{rows: rows}} <- Connection.query(connection, statement, params) do
        {:ok, Enum.group_by(Enum.map(rows, &allocation/1), & &1.resource_id)}
      end
    end

    defp allocation_interval(%Window{from: from, to: to}, ids) do
      statement = """
      AND a.occupied && tstzrange(
        $2::timestamptz - r.preparation_seconds * INTERVAL '1 second',
        $3::timestamptz + r.turnaround_seconds * INTERVAL '1 second',
        '[)'
      )
      """

      {statement, [ids, from, to]}
    end

    defp allocation_interval(nil, ids), do: {"", [ids]}

    defp allocation([id, resource_id, booking_id, from, to, released_at, expires_at]) do
      %Allocation{
        id: id,
        resource_id: resource_id,
        booking_id: booking_id,
        window: %Window{from: from, to: to},
        expires_at: expires_at,
        released_at: released_at
      }
    end

    defp one(connection, sql, params) do
      case Connection.query(connection, sql, params) do
        {:ok, %{rows: [row]}} -> {:ok, row}
        {:ok, %{rows: []}} -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end
  end
end
