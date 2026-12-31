defprotocol Reservo.Bookable do
  @moduledoc "Converts application structs to booking inputs without performing I/O."
  @doc "Returns only the properties needed by the booking engine."
  @spec to_resource(t()) :: Reservo.Resource.Input.t()
  def to_resource(value)
end
