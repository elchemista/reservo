defmodule Reservo.Storage do
  @moduledoc """
  Persistence contract for one Reservo engine.

  A reader is valid inside its snapshot callback. An adapter may return extra
  search candidates within the authorized selection. A commit must atomically
  compare resource revisions, write the changes and persist the command receipt.
  """

  alias Reservo.{Allocation, Booking, Resource}
  alias Reservo.Storage.{Batch, Bundle, ChangeSet, Page, Receipt, Selector, Slice}

  @type id :: String.t()
  @type store :: term()
  @type reader :: term()
  @type key ::
          {:bookings, id(), Reservo.Window.t()}
          | {:resource, id()}
          | {:booking, id()}
          | {:block, id()}
          | {:command, id(), id()}
  @type entity :: [Booking.t()] | Resource.t() | Booking.t() | Allocation.t() | Receipt.t()
  @type reason ::
          :not_found
          | :migration_required
          | :invalid_query
          | :invalid_cursor
          | :snapshot_expired
          | :stale_revision
          | :slot_taken
          | :hold_expired
          | :idempotency_conflict
          | :unavailable
          | :commit_unknown
          | :transaction_retry
          | :snapshot_isolation
  @type result(value) :: {:ok, value} | {:error, reason()}

  @doc "Runs related reads in one consistent view."
  @callback snapshot(store(), (reader() -> result(value))) :: result(value) when value: var
  @doc "Fetches one record or returns `{:error, :not_found}`."
  @callback fetch(reader(), key()) :: result(entity())
  @doc "Returns candidate resource IDs and revisions in stable order."
  @callback scan(reader(), Selector.t(), Page.t()) :: result(Batch.t())
  @doc "Loads resources, current rate plans and active allocations in one batch."
  @callback load(reader(), [id()], Slice.t()) :: result([Bundle.t()])
  @doc """
  Atomically applies a prepared command across all affected resources.

  * Claim `{caller_id, command_id}` once, even across concurrent clients.
    Before checking revisions, replay a matching receipt with `replayed?: true`
    or return `:idempotency_conflict` if the fingerprint differs.
  * Compare every expected revision (including both sides of a transfer).
    Reject stale writes with `:stale_revision`. Advance each affected revision
    exactly once. A new resource requires `:absent`.
  * Prevent overlapping active allocations, including blocks and buffers,
    and check hold expiry at write time. Return `:slot_taken` for conflicts.
  * Commit operations, revisions, receipt and event IDs together. Roll back
    all of them on rejection. Return `:commit_unknown` if the outcome is unknown.

  The guarantee must hold with independent writers and no cluster connectivity.
  Exercise it with `Reservo.Storage.ContractTest` against a disposable store.
  """
  @callback commit(store(), ChangeSet.t()) :: result(Receipt.t())

  @doc "Reports an enclosing transaction so events can be dispatched after its commit."
  @callback in_transaction?(store()) :: boolean()
  @optional_callbacks in_transaction?: 1
end
