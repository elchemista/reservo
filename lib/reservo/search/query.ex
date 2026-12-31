defmodule Reservo.Search.Query do
  @moduledoc false

  alias Reservo.{Command, Engine, RatePlan, Resource, Selection}
  alias Reservo.Window.Request

  @max_limit 100
  @max_flexibility_days 31

  defstruct [
    :window,
    :now,
    :max_total,
    :min_total,
    :facets,
    :cursor,
    :filters,
    :selection,
    :scope,
    :party_size,
    :sort,
    :limit,
    :source,
    :flexibility,
    :fingerprint,
    :pairs,
    :extras,
    alternatives?: false
  ]

  @type predicate ::
          {:eq | :gte | :lte, term()}
          | {:in, [term()]}
          | {:contains_all | :contains_any, [String.t()]}
          | {:between, number(), number()}
  @type selection :: Selection.t() | :all | [{String.t(), String.t()}]
  @type t :: %__MODULE__{}

  @spec cast(Engine.t(), selection(), map(), :dated | :catalog) :: {:ok, t()} | {:error, atom()}
  def cast(engine, selection, params, mode \\ :dated)

  def cast(engine, selection, params, mode) when is_map(params) do
    with {:ok, selection, scope} <- normalize_selection(selection),
         {:ok, window} <- cast_window(mode, params),
         :ok <- validate_span(window, engine.max_search_days),
         {:ok, filters} <-
           public_filters(params, engine, scope),
         {:ok, budget} <- normalize_budget(Map.get(params, :max_total)),
         {:ok, minimum} <- normalize_budget(Map.get(params, :min_total)),
         :ok <- validate_budget(minimum, budget),
         {:ok, facets} <- facets(Map.get(params, :facets, []), engine.allowed_filters),
         {:ok, fields} <- options(params) do
      query =
        struct!(
          __MODULE__,
          Map.merge(fields, %{
            selection: selection,
            scope: scope,
            window: window,
            filters: filters,
            pairs: group_pairs(selection),
            facets: facets,
            min_total: minimum,
            max_total: budget
          })
        )

      fingerprint =
        {
          engine.id,
          scope && {scope.module, scope.version},
          selection,
          window,
          filters,
          budget,
          minimum,
          facets,
          Map.get(params, :now),
          query.party_size,
          query.sort,
          query.extras,
          query.source
        }
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))

      {:ok, %{query | fingerprint: fingerprint}}
    end
  end

  def cast(_engine, _selection, _params, _mode), do: {:error, :invalid_query}

  @spec matches_filters?(map(), map(), map()) :: boolean()
  def matches_filters?(resource_attrs, rate_attrs, filters) do
    attributes = attributes(resource_attrs, rate_attrs)

    Enum.all?(filters, fn {field, predicate} ->
      matches?(Map.fetch(attributes, field), predicate)
    end)
  end

  @spec attributes(map(), map()) :: map()
  def attributes(resource_attrs, rate_attrs), do: Map.merge(resource_attrs, rate_attrs)

  @spec offsets(t()) :: [integer()]
  def offsets(%__MODULE__{flexibility: {before, days_after}}) do
    -before..days_after
    |> Enum.reject(&(&1 == 0))
    |> Enum.sort_by(&{abs(&1), &1})
  end

  defp cast_window(:dated, params), do: Request.cast(params[:window])

  defp cast_window(:catalog, params) do
    if is_nil(params[:window]) and is_nil(params[:min_total]) and is_nil(params[:max_total]) and
         Map.get(params, :extras, []) == [] and Map.get(params, :sort, :id) == :id and
         not Map.has_key?(params, :flexibility), do: {:ok, nil}, else: {:error, :invalid_query}
  end

  defp validate_budget(nil, _), do: :ok
  defp validate_budget(_, nil), do: :ok

  defp validate_budget(%{currency: currency, amount: low}, %{currency: currency, amount: high})
       when low <= high, do: :ok

  defp validate_budget(_, _), do: {:error, :invalid_query}

  defp facets(keys, allowed) when is_list(keys) do
    if Enum.all?(keys, &valid_field?(&1, allowed)),
      do: {:ok, Enum.sort(Enum.uniq(keys))},
      else: {:error, :invalid_query}
  end

  defp facets(_, _), do: {:error, :invalid_query}

  defp valid_field?(key, allowed),
    do: Resource.valid_text?(key) and key != "" and (is_nil(allowed) or key in allowed)

  defp validate_span(nil, _), do: :ok

  defp validate_span(window, limit) do
    if Request.within?(window, limit), do: :ok, else: {:error, :window_too_long}
  end

  defp group_pairs(:all), do: :all

  defp group_pairs(pairs) do
    Enum.reduce(pairs, %{}, fn {id, rate}, acc ->
      Map.update(acc, id, MapSet.new([rate]), &MapSet.put(&1, rate))
    end)
  end

  defp public_filters(params, engine, scope) do
    with {:ok, public} <-
           normalize_filters(Map.get(params, :filters, %{}), engine.allowed_filters),
         {:ok, required} <- normalize_filters(if(scope, do: scope.filters, else: %{}), nil),
         false <- Enum.any?(Map.keys(required), &Map.has_key?(public, &1)) do
      {:ok, Map.merge(public, required)}
    else
      _ -> {:error, :invalid_query}
    end
  end

  defp normalize_selection(%Selection{module: nil, filters: filters} = scope)
       when map_size(filters) > 0, do: {:ok, :all, scope}

  defp normalize_selection(%Selection{module: mod} = scope)
       when is_atom(mod) and not is_nil(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :member?, 3),
      do: {:ok, :all, scope},
      else: {:error, :invalid_selection}
  end

  defp normalize_selection(:all), do: {:ok, :all, nil}

  defp normalize_selection(pairs) when is_list(pairs) do
    if Enum.all?(pairs, fn
         {resource, plan} -> Command.valid_id?(resource) and Command.valid_id?(plan)
         _ -> false
       end) do
      {:ok, pairs |> Enum.uniq() |> Enum.sort(), nil}
    else
      {:error, :invalid_query}
    end
  end

  defp normalize_selection(_), do: {:error, :invalid_query}

  defp normalize_filters(filters, allowed) when is_map(filters) do
    Enum.reduce_while(filters, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with true <- valid_field?(key, allowed),
           {:ok, predicate} <- normalize_predicate(value) do
        {:cont, {:ok, Map.put(acc, key, predicate)}}
      else
        _ -> {:halt, {:error, :invalid_query}}
      end
    end)
  end

  defp normalize_filters(_filters, _allowed), do: {:error, :invalid_query}

  defp normalize_predicate({kind, value}) when kind in [:gte, :lte] and is_number(value),
    do: {:ok, {kind, value}}

  defp normalize_predicate({:between, low, high} = range)
       when is_number(low) and is_number(high) and low <= high, do: {:ok, range}

  defp normalize_predicate({op, tags}) when op in [:contains_all, :contains_any] do
    if tags != [] and Resource.valid_tags?(tags),
      do: {:ok, {op, Enum.sort(Enum.uniq(tags))}},
      else: {:error, :invalid_query}
  end

  defp normalize_predicate({:in, values}) when is_list(values) do
    if Enum.all?(values, &Resource.valid_attribute_value?/1),
      do: {:ok, {:in, values |> Enum.uniq() |> Enum.sort()}},
      else: {:error, :invalid_query}
  end

  defp normalize_predicate({:eq, value}), do: equality(value)
  defp normalize_predicate(value), do: equality(value)

  defp equality(value) do
    if Resource.valid_attribute_value?(value),
      do: {:ok, {:eq, value}},
      else: {:error, :invalid_query}
  end

  defp normalize_budget(nil), do: {:ok, nil}

  defp normalize_budget(%{amount: amount, currency: currency})
       when is_integer(amount) and amount >= 0 and is_binary(currency) do
    if Regex.match?(~r/\A[A-Z]{3}\z/, currency),
      do: {:ok, %{amount: amount, currency: currency}},
      else: {:error, :invalid_query}
  end

  defp normalize_budget(_), do: {:error, :invalid_query}

  defp options(params) do
    party_size = Map.get(params, :party_size, 1)
    sort = Map.get(params, :sort, :id)
    limit = Map.get(params, :limit, 20)
    source = Map.get(params, :source, :auto)
    now = Map.get(params, :now, DateTime.utc_now())
    cursor = Map.get(params, :cursor)
    flexibility = Map.get(params, :flexibility, %{})
    extras = Map.get(params, :extras, [])

    with true <- is_integer(party_size) and party_size in 1..2_147_483_647,
         true <- sort in [:id, :total],
         true <- is_integer(limit) and limit in 1..@max_limit,
         true <- source in [:auto, :storage],
         true <- is_struct(now, DateTime),
         true <- is_list(extras) and Enum.all?(extras, &RatePlan.valid_extra_id?/1),
         {:ok, offsets} <- flexibility(flexibility) do
      {:ok,
       %{
         party_size: party_size,
         sort: sort,
         limit: limit,
         source: source,
         now: now |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond),
         cursor: cursor,
         extras: Enum.sort(Enum.uniq(extras)),
         flexibility: offsets
       }}
    else
      _ -> {:error, :invalid_query}
    end
  end

  defp flexibility(params) when is_map(params) and not is_struct(params) do
    before = Map.get(params, :before_days, 0)
    days_after = Map.get(params, :after_days, 0)

    if is_integer(before) and before in 0..@max_flexibility_days and
         is_integer(days_after) and days_after in 0..@max_flexibility_days do
      {:ok, {before, days_after}}
    else
      {:error, :invalid_query}
    end
  end

  defp flexibility(_), do: {:error, :invalid_query}

  defp matches?({:ok, actual}, {:contains_all, tags}) when is_list(actual),
    do: Enum.all?(tags, &(&1 in actual))

  defp matches?({:ok, actual}, {:contains_any, tags}) when is_list(actual),
    do: Enum.any?(tags, &(&1 in actual))

  defp matches?({:ok, value}, {:between, low, high}) when is_number(value),
    do: value >= low and value <= high

  defp matches?({:ok, value}, {:eq, expected}), do: value === expected
  defp matches?({:ok, value}, {:in, values}), do: Enum.member?(values, value)
  defp matches?({:ok, value}, {:gte, lower}) when is_number(value), do: value >= lower
  defp matches?({:ok, value}, {:lte, upper}) when is_number(value), do: value <= upper
  defp matches?(_, _), do: false
end
