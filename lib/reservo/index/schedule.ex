defmodule Reservo.Index.Schedule do
  @moduledoc false

  alias Reservo.{Availability, Rules, Window}
  alias Reservo.Index.Hours
  alias Reservo.Search.Hours, as: SearchHours
  alias Reservo.Window.Request

  # ETS ordered_set keys are uncompressed. Keep one copy of each local
  # calendar and only its integer reference on each active resource posting.
  # The index owner is the sole writer, including during incremental updates.
  @max_groups 128
  @date_fields [:allowed_start_days, :allowed_end_days, :minimum_nights, :maximum_nights]

  def insert(table, resource) do
    key = key(resource)

    id =
      case :ets.lookup(table, key) do
        [] ->
          id = System.unique_integer([:positive])
          :ets.insert(table, {key, id, 1})
          id

        [{_, id, _}] ->
          :ets.update_counter(table, key, {3, 1})
          id
      end

    Hours.insert(table, resource, id)
    :ets.insert(table, {{:schedule, id, resource.id, nil}})
  end

  def delete(table, resource) do
    key = key(resource)
    id = :ets.lookup_element(table, key, 2)
    Hours.delete(table, resource, id)
    :ets.delete(table, {:schedule, id, resource.id, nil})
    if :ets.update_counter(table, key, {3, -1}) == 0, do: :ets.delete(table, key)
  end

  # A different check-in minute on every boat must not fragment the date
  # index. Known times have a separate lookup in Hours.
  defp key(resource) do
    rules = resource.rules
    base = Map.take(rules, @date_fields)

    seasons =
      for season <- Map.get(rules, :seasons, []),
          dates = Map.take(season.rules, @date_fields),
          map_size(dates) > 0,
          do: %{season | rules: dates}

    calendar = if seasons == [], do: base, else: Map.put(base, :seasons, seasons)
    {:schedule_group, {resource.time_zone, calendar}}
  end

  def candidates(_table, %{alternatives?: true}), do: :all

  def candidates(table, query) do
    groups = compatible_groups(table, query)

    case {groups, hour_filter(table, query)} do
      {[], _} -> MapSet.new()
      {:all, nil} -> :all
      {ids, nil} -> members(table, ids)
      {ids, window} -> Hours.candidates(table, window, ids)
    end
  end

  defp compatible_groups(_table, %{pairs: pairs})
       when is_map(pairs) and map_size(pairs) <= @max_groups,
       do: :all

  defp compatible_groups(table, query) do
    spec = [{{{:schedule_group, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}]

    # Bound work for inventories with a different calendar on every resource.
    case :ets.select(table, spec, @max_groups + 1) do
      {groups, _} when length(groups) <= @max_groups ->
        keep = for {_, id} = group <- groups, matches?(group, query), do: id
        if length(keep) == length(groups), do: :all, else: keep

      _ ->
        :all
    end
  end

  defp hour_filter(table, query) do
    if :ets.lookup_element(table, :fixed_clocks, 2, 0) > 0, do: SearchHours.filter(query)
  end

  defp matches?({{_zone, rules}, _id}, _query) when map_size(rules) == 0, do: true

  defp matches?({{zone, rules}, _id}, query) do
    case local_dates(query.window, zone) do
      {:ok, first, last} -> Availability.check_dates(Rules.on(rules, first), first, last) == :ok
      {:error, _} -> false
    end
  end

  defp local_dates(%Request{from: first, to: last}, _zone), do: {:ok, first, last}

  defp local_dates(%Window{} = window, zone) do
    with {:ok, first, last} <- Window.in_zone(window, zone) do
      {:ok, DateTime.to_date(first), DateTime.to_date(last)}
    end
  end

  defp members(table, keep) do
    for id <- keep,
        [resource_id] <- :ets.match(table, {{:schedule, id, :"$1", nil}}),
        into: MapSet.new(),
        do: resource_id
  end
end
