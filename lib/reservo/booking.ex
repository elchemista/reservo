defmodule Reservo.Booking do
  @moduledoc "A temporary, expired, confirmed or cancelled reservation and its agreed price."
  @enforce_keys [
    :id,
    :resource_id,
    :version,
    :status,
    :window,
    :allocation_id,
    :party_size,
    :quote
  ]
  defstruct @enforce_keys ++ [:expires_at, :rate_plan_id, :rate_plan_version, selected_extras: []]

  @doc "Resolves expired holds without requiring a background worker."
  @spec current(t(), DateTime.t()) :: t()
  def current(%__MODULE__{status: :held, expires_at: until} = hold, now) do
    if DateTime.after?(until, now), do: hold, else: %{hold | status: :expired}
  end

  def current(booking, _now), do: booking

  @type t :: %__MODULE__{
          id: Reservo.Storage.id(),
          resource_id: Reservo.Storage.id(),
          version: pos_integer(),
          status: :confirmed | :cancelled | :held | :expired,
          expires_at: DateTime.t() | nil,
          window: Reservo.Window.t(),
          allocation_id: Reservo.Storage.id(),
          party_size: pos_integer(),
          quote: map(),
          selected_extras: [String.t()],
          rate_plan_id: Reservo.Storage.id() | nil,
          rate_plan_version: pos_integer() | nil
        }
end
