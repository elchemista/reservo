if Code.ensure_loaded?(Ecto.Adapters.SQL) and Code.ensure_loaded?(Postgrex) do
  defmodule Reservo.Storage.Postgres do
    @moduledoc """
    Default storage adapter, using an application-owned PostgreSQL Ecto repo.

    The adapter accepts `:repo`, `:prefix` (defaults to `"public"`) and an
    optional query `:timeout` and whole-read `:snapshot_timeout`. Run the migration before using the adapter.
    An enclosing transaction must use repeatable read or serializable isolation.
    """

    @behaviour Reservo.Storage

    alias Reservo.Storage
    alias Reservo.Storage.{Batch, Bundle, ChangeSet, Page, Receipt, Selector, Slice}
    alias Reservo.Storage.Postgres.{Connection, Read, Write}

    @doc "Reads through one PostgreSQL MVCC snapshot."
    @impl true
    @spec snapshot(keyword(), (term() -> Storage.result(value))) :: Storage.result(value)
          when value: var
    def snapshot(opts, read), do: Connection.snapshot(opts, read)

    @doc "Reads a resource, booking, block, or command receipt."
    @impl true
    @spec fetch(term(), Storage.key()) :: Storage.result(Storage.entity())
    def fetch(reader, key) do
      Connection.read(reader, &Read.fetch(&1, key))
    end

    @doc "Scans candidate resources in stable ID order."
    @impl true
    @spec scan(term(), Selector.t(), Page.t()) :: Storage.result(Batch.t())
    def scan(reader, selector, page) do
      Connection.read(reader, &Read.scan(&1, reader.token, selector, page))
    end

    @doc "Loads resources, current tariffs, and active occupations in bounded queries."
    @impl true
    @spec load(term(), [Storage.id()], Slice.t()) :: Storage.result([Bundle.t()])
    def load(reader, ids, slice) do
      Connection.read(reader, &Read.load(&1, ids, slice))
    end

    @doc "Applies a command and records its receipt in the same transaction."
    @impl true
    @spec commit(keyword(), ChangeSet.t()) :: Storage.result(Receipt.t())
    def commit(opts, changes), do: Connection.commit(opts, &Write.commit(&1, changes))

    @doc "Returns whether the caller already owns an Ecto transaction."
    @impl true
    @spec in_transaction?(keyword()) :: boolean()
    def in_transaction?(opts) do
      repo = Keyword.fetch!(opts, :repo)
      repo.in_transaction?()
    end
  end
end
