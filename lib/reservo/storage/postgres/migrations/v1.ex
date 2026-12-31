if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Reservo.Storage.Postgres.Migrations.V1 do
    @moduledoc """
    Installs the first version of the PostgreSQL storage schema.

    Call `up/0` and `down/0` from your application's Ecto migration. The
    migration prefix must match the prefix configured on the Reservo adapter.
    """

    import Ecto.Migration, only: [execute: 1, prefix: 0]
    alias Reservo.Storage.Postgres.Names

    @doc "Creates the storage tables and the overlap constraint."
    @spec up() :: :ok
    def up do
      tables = tables()

      execute("CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public")

      execute("""
      CREATE TABLE #{tables.resources} (
        id text COLLATE "C" PRIMARY KEY,
        revision bigint NOT NULL CHECK (revision > 0),
        active boolean NOT NULL,
        capacity integer NOT NULL CHECK (capacity > 0),
        preparation_seconds integer NOT NULL CHECK (preparation_seconds >= 0),
        turnaround_seconds integer NOT NULL CHECK (turnaround_seconds >= 0),
        schedule_zone text NOT NULL,
        check_in_us bigint[] NOT NULL,
        check_out_us bigint[] NOT NULL,
        attributes jsonb NOT NULL,
        payload bytea NOT NULL
      )
      """)

      execute(
        "CREATE INDEX reservo_resources_active_capacity ON #{tables.resources} (capacity, id) WHERE active"
      )

      execute("""
      CREATE INDEX reservo_resources_active_hours
        ON #{tables.resources} USING gin (check_in_us, check_out_us) WHERE active
      """)

      execute("""
      CREATE TABLE #{tables.rate_plans} (
        resource_id text COLLATE "C" NOT NULL REFERENCES #{tables.resources}(id),
        id text COLLATE "C" NOT NULL,
        version bigint NOT NULL CHECK (version > 0),
        attributes jsonb NOT NULL,
        payload bytea NOT NULL,
        PRIMARY KEY (resource_id, id, version)
      )
      """)

      execute("""
      CREATE TABLE #{tables.bookings} (
        id text COLLATE "C" NOT NULL,
        version bigint NOT NULL CHECK (version > 0),
        resource_id text COLLATE "C" NOT NULL REFERENCES #{tables.resources}(id),
        payload bytea NOT NULL,
        starts_at timestamptz NOT NULL,
        ends_at timestamptz NOT NULL CHECK (ends_at > starts_at),
        inserted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
        PRIMARY KEY (id, version)
      )
      """)

      execute("""
      CREATE INDEX reservo_booking_period ON #{tables.bookings} (resource_id, starts_at, ends_at)
      """)

      execute("""
      CREATE TABLE #{tables.allocations} (
        id text COLLATE "C" PRIMARY KEY,
        resource_id text COLLATE "C" NOT NULL REFERENCES #{tables.resources}(id),
        booking_id text COLLATE "C",
        occupied tstzrange NOT NULL CHECK (
          NOT isempty(occupied) AND NOT lower_inf(occupied) AND NOT upper_inf(occupied)
          AND isfinite(lower(occupied)) AND isfinite(upper(occupied))
          AND lower_inc(occupied) AND NOT upper_inc(occupied)
        ),
        expires_at timestamptz,
        released_at timestamptz,
        CONSTRAINT reservo_allocations_overlap EXCLUDE USING gist
          (resource_id WITH =, occupied WITH &&) WHERE (released_at IS NULL)
      )
      """)

      execute("""
      CREATE INDEX reservo_open_holds ON #{tables.allocations} (resource_id, expires_at)
        WHERE released_at IS NULL AND expires_at IS NOT NULL
      """)

      execute("""
      CREATE TABLE #{tables.commands} (
        caller_id text COLLATE "C" NOT NULL,
        command_id text COLLATE "C" NOT NULL,
        fingerprint bytea NOT NULL,
        receipt bytea NOT NULL,
        inserted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
        PRIMARY KEY (caller_id, command_id)
      )
      """)

      :ok
    end

    @doc "Drops the Reservo tables in the current migration prefix."
    @spec down() :: :ok
    def down do
      tables = tables()

      for kind <- [:commands, :allocations, :bookings, :rate_plans, :resources] do
        execute("DROP TABLE #{Map.fetch!(tables, kind)}")
      end

      :ok
    end

    defp tables do
      prefix = prefix() || "public"

      Map.new([:resources, :rate_plans, :bookings, :allocations, :commands], fn table ->
        {table, Names.table(prefix, table)}
      end)
    end
  end
end
