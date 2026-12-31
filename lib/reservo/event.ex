defmodule Reservo.Event do
  @moduledoc "A committed change. References and revisions suffice to refresh authorized views."
  @enforce_keys [:id, :type, :occurred_at, :changes]
  defstruct @enforce_keys ++ [schema_version: 1, booking_id: nil, booking_version: nil]

  @type effect :: :updated | :allocated | :moved | :released
  @type change :: %{resource_id: Reservo.Storage.id(), revision: pos_integer(), effect: effect()}
  @type t :: %__MODULE__{
          id: Reservo.Storage.id(),
          type: atom(),
          occurred_at: DateTime.t(),
          changes: [change()],
          schema_version: pos_integer(),
          booking_id: Reservo.Storage.id() | nil,
          booking_version: pos_integer() | nil
        }
end
