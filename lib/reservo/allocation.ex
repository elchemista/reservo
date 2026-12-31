defmodule Reservo.Allocation do
  @moduledoc "An occupied interval, including preparation and turnaround. A nil booking ID denotes a manual block."
  @enforce_keys [:id, :resource_id, :window]
  defstruct @enforce_keys ++ [:booking_id, :released_at, :expires_at]

  @doc "Checks whether the allocation blocks a new reservation at the given instant."
  @spec active?(t(), DateTime.t()) :: boolean()
  def active?(%__MODULE__{released_at: nil, expires_at: %DateTime{} = until}, now),
    do: DateTime.after?(until, now)

  def active?(%__MODULE__{released_at: nil}, _), do: true
  def active?(_, _), do: false

  @type t :: %__MODULE__{
          id: Reservo.Storage.id(),
          resource_id: Reservo.Storage.id(),
          window: Reservo.Window.t(),
          booking_id: Reservo.Storage.id() | nil,
          expires_at: DateTime.t() | nil,
          released_at: DateTime.t() | nil
        }
end
