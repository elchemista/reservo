defmodule Reservo.Index.Generation do
  @moduledoc false

  alias Reservo.{Availability, Pricing, Search, Window}
  alias Reservo.Index.{Hours, Retention, Schedule}
  alias Reservo.Search.Query
  alias Reservo.Window.Request

  defstruct [:id, :coverage, :resources, :omitted, :postings, :fields]

  def new(coverage, fields) do
    opts = [:compressed, :protected, read_concurrency: true]

    %__MODULE__{
      id: :crypto.strong_rand_bytes(16),
      coverage: coverage,
      resources: :ets.new(:reservo_resources, [:ordered_set | opts]),
      omitted: :ets.new(:reservo_omitted, [:set | opts]),
      postings: :ets.new(:reservo_postings, [:ordered_set | opts]),
      fields: fields
    }
  end

  def delete(%__MODULE__{} = generation) do
    Enum.each(tables(generation), &:ets.delete/1)
    :ok
  end

  def delete(nil), do: :ok

  def insert(%__MODULE__{} = generation, projected) do
    Enum.each(projected, &insert_one(generation, &1))
  end

  # Keep just enough metadata to reconcile a later reactivation or update.
  # Excluded IDs never participate in a scan of projected resources.
  defp insert_one(generation, {:omitted, id, revision, zone}) do
    Hours.add_zone(generation.postings, zone)
    :ets.insert(generation.omitted, {id, revision, zone})
  end

  defp insert_one(generation, %{bundle: %{resource: resource}} = projection) do
    Hours.add_zone(generation.postings, resource.time_zone)
    :ets.insert(generation.resources, {resource.id, resource.revision, projection})
    :ets.insert(generation.postings, postings(projection, generation.fields))

    if generation.fields.schedule and resource.active,
      do: Schedule.insert(generation.postings, resource)
  end

  def apply_changes(active, stage) do
    :ets.foldl(
      fn {id, _, projection}, :ok ->
        replace_projection(active, id, projection)
      end,
      :ok,
      stage.resources
    )

    :ets.foldl(
      fn {id, revision, zone}, :ok ->
        replace_projection(active, id, {:omitted, id, revision, zone})
      end,
      :ok,
      stage.omitted
    )

    %{active | id: stage.id}
  end

  defp replace_projection(active, id, projection) do
    case fetch(active, id) do
      {:ok, _, {:omitted, _, _, zone}} ->
        Hours.remove_zone(active.postings, zone)
        :ets.delete(active.omitted, id)

      {:ok, _, previous} ->
        Hours.remove_zone(active.postings, previous.bundle.resource.time_zone)
        delete_postings(active, previous)
        :ets.delete(active.resources, id)

      :missing ->
        :ok
    end

    insert_one(active, projection)
    :ok
  end

  defp delete_postings(active, projection) do
    resource = projection.bundle.resource
    if active.fields.schedule and resource.active, do: Schedule.delete(active.postings, resource)

    projection
    |> postings(active.fields)
    |> Enum.each(&:ets.delete_object(active.postings, &1))
  end

  def fetch(nil, _id), do: :missing

  def fetch(generation, id) do
    case :ets.lookup(generation.resources, id) do
      [{^id, revision, projection}] -> {:ok, revision, projection}
      [] -> fetch_omitted(generation.omitted, id)
    end
  end

  defp fetch_omitted(table, id) do
    case :ets.lookup(table, id) do
      [{^id, revision, zone}] -> {:ok, revision, {:omitted, id, revision, zone}}
      [] -> :missing
    end
  end

  def revision(nil, _id), do: :missing

  def revision(generation, id) do
    value =
      :ets.lookup_element(generation.resources, id, 2, nil) ||
        :ets.lookup_element(generation.omitted, id, 2, nil)

    if value, do: {:ok, value}, else: :missing
  end

  def revisions(nil), do: %{}

  def revisions(generation) do
    for table <- [generation.resources, generation.omitted],
        row <- :ets.select(table, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]),
        into: %{},
        do: row
  end

  def size(nil), do: 0
  def size(generation), do: :ets.info(generation.resources, :size)
  def omitted_count(nil), do: 0
  def omitted_count(generation), do: :ets.info(generation.omitted, :size)

  def memory(nil), do: 0

  def memory(generation) do
    Enum.sum_by(tables(generation), &:ets.info(&1, :memory)) * :erlang.system_info(:wordsize)
  end

  def alive?(generation), do: Enum.all?(tables(generation), &(:ets.info(&1) != :undefined))
  defp tables(generation), do: [generation.resources, generation.omitted, generation.postings]

  def covers?(generation, nil, _query), do: omitted_count(generation) == 0

  def covers?(generation, window, query) do
    Window.covers?(generation.coverage, window) or covers_dates?(generation, query)
  end

  defp covers_dates?(generation, %{alternatives?: false, window: %Request{} = request}) do
    zones = Hours.zones(generation.postings)
    zones != [] and Enum.all?(zones, &Retention.covers_dates?(generation.coverage, request, &1))
  end

  defp covers_dates?(_, _), do: false

  def project(bundle, coverage, fields) do
    case Retention.project(bundle, coverage, fields) do
      {:omitted, _, _, _} = marker -> marker
      current -> build_projection(current, coverage, fields)
    end
  end

  defp build_projection(bundle, coverage, fields) do
    resource = bundle.resource

    plans = Search.latest_plans(bundle.rate_plans)

    # A flat tariff needs no yearly arrays and an empty calendar has no masks.
    pricing =
      for plan <- plans,
          fields.cache_prices,
          plan.seasons != [],
          {:ok, bitmap} <- [Pricing.prepare(plan, coverage, resource.time_zone)],
          into: %{} do
        {{plan.id, plan.version}, bitmap}
      end

    # Hold deadlines can pass without an event or revision change.
    {holds, permanent} = Enum.split_with(bundle.allocations, &Map.get(&1, :expires_at))
    calendar = calendar(resource, permanent, coverage)
    # A prepared calendar already holds the exact intervals needed for conflicts.
    allocations = if calendar, do: holds, else: bundle.allocations

    %{
      bundle: %{bundle | rate_plans: plans, allocations: allocations},
      calendar: calendar,
      pricing: pricing
    }
  end

  defp calendar(_resource, [], _coverage), do: nil

  defp calendar(resource, allocations, coverage) do
    case Availability.prepare(resource, allocations, Availability.bounds(resource, coverage)) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  def fold(generation, query, acc, reduce) do
    if fits_any_resource?(generation.postings, query.party_size) do
      fold_results(generation, query, acc, reduce)
    else
      acc
    end
  end

  defp fits_any_resource?(postings, party_size) do
    # Attribute fields are strings. An atom separates capacity keys and lets
    # ordered_set find the largest capacity without scanning the resources.
    case :ets.prev(postings, {:capacity, :upper_bound, nil, nil}) do
      {:capacity, capacity, _, _} -> capacity >= party_size
      _ -> false
    end
  end

  defp fold_results(generation, query, acc, reduce) do
    case matching_ids(generation, query) do
      :all ->
        table = generation.resources
        fold_table(generation, :ets.first(table), acc, reduce)

      ids ->
        Enum.reduce_while(ids, acc, &fold_candidate(generation, &1, &2, reduce))
    end
  end

  defp fold_candidate(generation, id, value, reduce) do
    case fetch(generation, id) do
      {:ok, _, {:omitted, _, _, _}} -> {:cont, value}
      {:ok, _rev, projection} -> reduce.(projection, value)
      :missing -> {:cont, value}
    end
  end

  defp fold_table(_generation, :"$end_of_table", acc, _reduce), do: acc

  defp fold_table(generation, id, acc, reduce) do
    case fold_candidate(generation, id, acc, reduce) do
      {:cont, value} -> fold_table(generation, :ets.next(generation.resources, id), value, reduce)
      {:halt, value} -> value
    end
  end

  defp matching_ids(generation, query) do
    scheduled =
      if generation.fields.schedule and not is_nil(query.window),
        do: Schedule.candidates(generation.postings, query),
        else: :all

    cond do
      scheduled == :all ->
        attribute_ids(generation, query)

      # For a selective schedule, checking the remaining offers directly
      # avoids materializing large posting sets for common attributes.
      MapSet.size(scheduled) * 4 <= size(generation) ->
        restrict_selection(scheduled, query.pairs)

      true ->
        intersect(scheduled, attribute_ids(generation, query))
    end
  end

  defp restrict_selection(ids, :all), do: ids
  defp restrict_selection(ids, authorized), do: MapSet.filter(ids, &Map.has_key?(authorized, &1))

  defp intersect(ids, :all), do: ids
  defp intersect(ids, filtered), do: MapSet.intersection(ids, filtered)

  defp attribute_ids(generation, query) do
    sets =
      Enum.flat_map(query.filters, fn {field, predicate} ->
        if indexed?(field, generation.fields.attributes) do
          lookup_pairs(generation.postings, field, predicate)
        else
          []
        end
      end)

    sets =
      case query.selection do
        :all -> sets
        pairs -> [MapSet.new(pairs) | sets]
      end

    case Enum.sort_by(sets, &MapSet.size/1) do
      [] ->
        :all

      [minimum | rest] ->
        rest
        |> Enum.reduce(minimum, &MapSet.intersection/2)
        |> MapSet.new(&elem(&1, 0))
    end
  end

  defp lookup_pairs(table, field, {:eq, value}), do: lookup_pairs(table, field, {:in, [value]})

  defp lookup_pairs(table, field, {:in, values}) do
    pairs =
      for value <- values,
          [resource_id, plan_id] <- :ets.match(table, {{field, value, :"$1", :"$2"}}),
          into: MapSet.new() do
        {resource_id, plan_id}
      end

    [pairs]
  end

  defp lookup_pairs(table, field, {:contains_any, tags}),
    do: lookup_pairs(table, field, {:in, Enum.map(tags, &{:tag, &1})})

  defp lookup_pairs(table, field, {:between, low, high}),
    do: numeric_pairs(table, field, [{:>=, :"$1", low}, {:"=<", :"$1", high}])

  defp lookup_pairs(table, field, {:contains_all, tags}) do
    Enum.flat_map(tags, &lookup_pairs(table, field, {:eq, {:tag, &1}}))
  end

  defp lookup_pairs(table, field, {kind, limit}) when kind in [:gte, :lte] do
    operator = if kind == :gte, do: :>=, else: :"=<"

    numeric_pairs(table, field, [{operator, :"$1", limit}])
  end

  defp numeric_pairs(table, field, guards) do
    spec = [
      {{{field, :"$1", :"$2", :"$3"}}, [{:is_number, :"$1"} | guards], [{{:"$2", :"$3"}}]}
    ]

    [MapSet.new(:ets.select(table, spec))]
  end

  defp postings(%{bundle: %{resource: %{active: false}}}, _fields), do: []

  defp postings(%{bundle: %{resource: resource, rate_plans: plans}}, fields) do
    capacity = {{:capacity, resource.capacity, resource.id, nil}}

    [capacity | attribute_postings(resource, plans, fields.attributes)]
  end

  defp attribute_postings(resource, plans, fields) do
    for plan <- plans,
        {field, value} <- Query.attributes(resource.attributes, plan.attributes),
        indexed?(field, fields),
        value <- indexed_values(value) do
      {{field, value, resource.id, plan.id}}
    end
  end

  defp indexed_values(tags) when is_list(tags), do: Enum.map(tags, &{:tag, &1})
  defp indexed_values(value), do: [value]

  defp indexed?(_key, :all), do: true
  defp indexed?(key, fields), do: MapSet.member?(fields, key)
end
