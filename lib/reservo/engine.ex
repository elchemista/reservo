defmodule Reservo.Engine do
  @moduledoc "Configuration for a Reservo instance."
  @enforce_keys [:id, :storage]
  defstruct [
    :id,
    :storage,
    :index,
    cluster: :local,
    allowed_filters: nil,
    dispatch: :automatic,
    index_options: [],
    max_search_days: 3660
  ]

  @type t :: %__MODULE__{
          id: term(),
          storage: {module(), term()},
          index: term(),
          cluster: Reservo.Cluster.config(),
          allowed_filters: [String.t()] | nil,
          dispatch: :automatic | :deferred,
          index_options: keyword(),
          max_search_days: pos_integer()
        }

  @doc false
  @spec in_transaction?(t()) :: boolean()
  def in_transaction?(%__MODULE__{storage: {adapter, store}}) do
    function_exported?(adapter, :in_transaction?, 1) and adapter.in_transaction?(store)
  end
end
