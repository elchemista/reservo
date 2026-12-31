defmodule Reservo.Resource do
  @moduledoc """
  Behaviour for projecting one application record into a bookable resource.

  Implement the callbacks on the record's struct or on a separate module.
  Pass the struct directly, or pass `{MyApp.BoatResource, boat}` to
  `Reservo.register_resource/3` and `Reservo.update_resource/5`. The host
  chooses the module. Each callback must be pure and use the supplied record.

  Only the validated projection is stored. Reads, index rebuilds and bookings
  use that projection without loading application modules or fetching the
  original record. Resubmit a changed record with its current revision.
  """

  alias Reservo.{Bookable, Rules}
  alias Reservo.Resource.Input

  @doc "Returns the maximum party size for this record."
  @callback capacity(record :: term()) :: pos_integer()

  @doc "Returns the IANA time zone of this record."
  @callback time_zone(record :: term()) :: String.t()

  @doc "Returns this record's booking rules, including any seasonal restrictions."
  @callback rules(record :: term()) :: map()

  @doc "Returns searchable attributes. An absent callback yields an empty map."
  @callback attributes(record :: term()) :: Input.attributes()

  @optional_callbacks attributes: 1

  @enforce_keys [:id, :revision, :capacity, :time_zone]
  defstruct [:id, :revision, :capacity, :time_zone, active: true, rules: %{}, attributes: %{}]

  @type t :: %__MODULE__{
          id: Reservo.Storage.id(),
          revision: pos_integer(),
          capacity: pos_integer(),
          time_zone: String.t(),
          active: boolean(),
          rules: Rules.t(),
          attributes: map()
        }

  @doc "Extracts and validates the booking data from an application value."
  @spec cast(Reservo.Storage.id(), pos_integer(), term()) :: {:ok, t()} | {:error, atom()}
  def cast(id, revision, value) do
    with %Input{} = input <- input(value),
         true <- is_integer(input.capacity) and input.capacity in 1..2_147_483_647,
         true <- is_binary(input.time_zone) and input.time_zone != "",
         {:ok, _} <-
           DateTime.shift_zone(
             ~U[2025-01-01 00:00:00Z],
             input.time_zone,
             Reservo.Window.time_zone_database()
           ),
         true <- valid_attributes?(input.attributes),
         {:ok, rules} <- Rules.cast(input.rules) do
      {:ok,
       struct!(
         __MODULE__,
         Map.merge(Map.from_struct(input), %{id: id, revision: revision, rules: rules})
       )}
    else
      _ -> {:error, :invalid_resource}
    end
  end

  # The explicit adapter takes precedence, then existing Bookable
  # implementations, then a behaviour declared by the struct itself.
  defp input({module, record}) when is_atom(module), do: project(module, record)

  defp input(value) do
    case Bookable.impl_for(value) do
      nil when is_struct(value) -> project(value.__struct__, value)
      nil -> :invalid
      impl -> impl.to_resource(value)
    end
  end

  defp project(module, record) do
    if resource_module?(module) do
      %Input{
        capacity: module.capacity(record),
        time_zone: module.time_zone(record),
        rules: module.rules(record),
        attributes:
          if(function_exported?(module, :attributes, 1), do: module.attributes(record), else: %{})
      }
    else
      :invalid
    end
  end

  defp resource_module?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__info__, 1) and
      Enum.any?(Keyword.get_values(module.__info__(:attributes), :behaviour), &(__MODULE__ in &1)) and
      Enum.all?([:capacity, :time_zone, :rules], &function_exported?(module, &1, 1))
  end

  @doc false
  @spec valid_attributes?(term()) :: boolean()
  def valid_attributes?(attributes) when is_map(attributes) and not is_struct(attributes) do
    Enum.all?(attributes, fn {key, value} ->
      valid_text?(key) and key != "" and (valid_attribute_value?(value) or valid_tags?(value))
    end)
  end

  def valid_attributes?(_), do: false

  @doc false
  @spec valid_tags?(term()) :: boolean()
  def valid_tags?(tags), do: is_list(tags) and Enum.all?(tags, &(valid_text?(&1) and &1 != ""))

  @doc false
  @spec valid_attribute_value?(term()) :: boolean()
  def valid_attribute_value?(value),
    do: is_number(value) or is_boolean(value) or valid_text?(value)

  @doc false
  @spec valid_text?(term()) :: boolean()
  def valid_text?(value),
    do: is_binary(value) and String.valid?(value) and :binary.match(value, <<0>>) == :nomatch
end
