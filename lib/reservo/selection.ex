defmodule Reservo.Selection do
  @moduledoc """
  A server-defined subset of offers. Use `where/1` for indexed attributes that
  are controlled by the host, such as a tenant key and an immutable plan audience.
  These mandatory filters are separate from public query fields. Plan attributes
  override resource attributes, so never allow clients to write scope fields.

  For a separate local index, pass a trusted module and a pinned snapshot to
  `new/4`. The callback runs on surviving offers before pricing. Keep it pure,
  constant time and free of database calls. Use a stable version for pagination.
  Reauthorize every write against current host data.
  """
  @enforce_keys [:filters]
  defstruct [:filters, :module, :snapshot, :version]

  @type t :: %__MODULE__{
          filters: map(),
          module: module() | nil,
          snapshot: term(),
          version: term()
        }
  @callback member?(snapshot :: term(), resource_id :: String.t(), rate_plan_id :: String.t()) ::
              boolean()

  @doc "Restricts the search to a nonempty set of host-defined attribute filters."
  @spec where(map()) :: t()
  def where(filters) when is_map(filters) and map_size(filters) > 0,
    do: %__MODULE__{filters: filters}

  @doc "Intersects mandatory filters with a host snapshot, for example a geographic ETS index."
  @spec new(module(), term(), term(), map()) :: t()
  def new(module, snapshot, version, filters \\ %{})
      when is_atom(module) and not is_nil(module) and is_map(filters) do
    %__MODULE__{module: module, snapshot: snapshot, version: version, filters: filters}
  end

  @doc false
  @spec member?(t() | nil, String.t(), String.t()) :: boolean()
  def member?(nil, _, _), do: true
  def member?(%__MODULE__{module: nil}, _, _), do: true

  def member?(%__MODULE__{module: mod, snapshot: ref}, resource, plan) do
    case mod.member?(ref, resource, plan) do
      answer when is_boolean(answer) -> answer
      _ -> throw({__MODULE__, :invalid_selection})
    end
  rescue
    ArgumentError -> throw({__MODULE__, :invalid_selection})
  end
end
