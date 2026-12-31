defmodule Reservo.Resource.Input do
  @moduledoc "Booking properties supplied by the calling application."
  @enforce_keys [:capacity, :time_zone]
  defstruct [:capacity, :time_zone, rules: %{}, attributes: %{}]

  @type attributes :: %{optional(String.t()) => String.t() | [String.t()] | number() | boolean()}
  @type t :: %__MODULE__{
          capacity: pos_integer(),
          time_zone: String.t(),
          rules: map(),
          attributes: attributes()
        }
end

defimpl Reservo.Bookable, for: Reservo.Resource.Input do
  def to_resource(input), do: input
end
