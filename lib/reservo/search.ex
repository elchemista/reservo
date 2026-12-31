defmodule Reservo.Search do
  @moduledoc """
  Searches authorized resource and rate plan pairs using one pricing and availability pipeline.

  Queries accept a window, party size, typed attribute filters and an optional budget.
  Results include their data source and the time it was verified. Entries needing a manual
  quote appear in a separate list. Each cursor belongs to one query and data revision.
  Pass `source: :storage` for direct storage reads.
  """

  alias Reservo.{Availability, Command, Engine, Index, Pricing, Selection, Window}
  alias Reservo.Search.{Hours, Query, Reader}
  alias Reservo.Storage.{Bundle, Selector, Slice}
  alias Reservo.Window.Request

  @cursor_version 1

  @typedoc "A caller-authorized set of resource and rate plan pairs, or a full inventory view."
  @type selection :: Query.selection()
  @typedoc "A sale option for one resource, plan and window."
  @type entry :: %{
          resource_id: String.t(),
          rate_plan_id: String.t(),
          rate_plan_version: pos_integer(),
          revision: pos_integer(),
          window: Window.t() | nil,
          total: %{amount: non_neg_integer(), currency: String.t()} | nil,
          lines: list(),
          missing: list()
        }
  @typedoc "A bounded result page from a single data revision."
  @type page :: %{
          entries: [entry()],
          quote_required: [entry()],
          next_cursor: term(),
          facets: map(),
          source: :index | :storage,
          as_of: DateTime.t()
        }

  @doc "Returns available options for the requested interval."
  @spec search(Engine.t(), selection(), map()) :: {:ok, page()} | {:error, atom()}
  def search(engine, selection, params) do
    :telemetry.span([:reservo, :search], %{}, fn ->
      result = build_search(engine, selection, params, :dated)

      telemetry =
        case result do
          {:ok, page} ->
            %{
              source: page.source,
              entries: length(page.entries),
              quote_required: length(page.quote_required)
            }

          {:error, reason} ->
            %{error: reason}
        end

      {result, telemetry}
    end)
  end

  @doc "Browses authorized offers without reading the calendar or calculating totals."
  @spec catalog(Engine.t(), selection(), map()) :: {:ok, page()} | {:error, atom()}
  def catalog(engine, selection, params), do: build_search(engine, selection, params, :catalog)

  defp build_search(engine, selection, params, mode) do
    with {:ok, query} <- Query.cast(engine, selection, params, mode),
         {:ok, cursor} <- decode_cursor(query),
         query <- apply_cursor(query, cursor),
         {:ok, result} <- run_page(engine, query, cursor) do
      {:ok, build_page(query, result)}
    end
  end

  @doc "Stops at the first option available at a fully calculated price within budget."
  @spec any_available?(Engine.t(), selection(), map()) :: {:ok, boolean()} | {:error, atom()}
  def any_available?(engine, selection, params) do
    with {:ok, query} <- Query.cast(engine, selection, params),
         reduce = &find_priced(&1, &2, query),
         {:ok, available?, _source, _as_of, _version} <-
           run(engine, query, Request.bounds(query.window), false, reduce, nil) do
      {:ok, available?}
    end
  end

  defp find_priced(projected, _acc, query) do
    if Enum.any?(options(projected, query, query.window), & &1.total),
      do: {:halt, true},
      else: {:cont, false}
  end

  @doc """
  Finds distinct alternative local dates within explicitly supplied flexibility.

  Set `flexibility: %{before_days: 3, after_days: 7}` to keep the original duration,
  party size, filters and budget. Dates nearest to the request appear first. The
  operation loads a single expanded interval and does not reserve anything.
  """
  @spec alternatives(Engine.t(), selection(), map()) :: {:ok, list()} | {:error, atom()}
  def alternatives(engine, selection, params) do
    with {:ok, query} <- Query.cast(engine, selection, params) do
      case Query.offsets(query) do
        [] -> {:ok, []}
        offsets -> alternative_options(engine, query, offsets)
      end
    end
  end

  defp run_page(engine, query, cursor) do
    initial = {:gb_trees.empty(), Map.new(query.facets, &{&1, %{}}), <<0::256>>}
    bounds = query.window && Request.bounds(query.window)
    reduce = &collect_page(&1, &2, query, cursor && cursor.key)

    case run(engine, query, bounds, initial, reduce, cursor) do
      {:ok, {tree, facets, version}, source, as_of, _generation} ->
        if cursor && cursor.version != version do
          {:error, :invalid_cursor}
        else
          {:ok, {tree, facets, source, as_of, version}}
        end

      {:error, _} = error ->
        error
    end
  end

  defp run(_engine, %{selection: []} = query, _window, acc, _reduce, _cursor) do
    {:ok, acc, :storage, query.now, :empty}
  end

  defp run(engine, query, window, acc, reduce, cursor) do
    if (cursor && cursor.source == :storage) || query.source == :storage do
      run_storage(engine, query, window, acc, reduce)
    else
      read_index(engine, query, window, acc, reduce)
    end
  catch
    {Selection, :invalid_selection} -> {:error, :invalid_selection}
  end

  defp read_index(engine, query, window, acc, reduce) do
    case Index.read(engine, window, query, acc, reduce) do
      {:ok, value, as_of, version} ->
        {:ok, value, :index, as_of, version}

      {:error, :index_unavailable} ->
        run_storage(engine, query, window, acc, reduce)
    end
  end

  defp run_storage(%Engine{storage: {adapter, store}}, query, window, acc, reduce) do
    selector = %Selector{
      mode: :search,
      selection: query.selection,
      filters: query.filters,
      capacity: query.party_size,
      hours: Hours.filter(query)
    }

    slice = %Slice{window: window, selection: query.selection, allocations?: not is_nil(window)}
    as_of = DateTime.utc_now()

    case adapter.snapshot(store, &scan_storage(adapter, &1, selector, slice, acc, reduce)) do
      {:ok, value} -> {:ok, value, :storage, as_of, nil}
      {:error, _} = error -> error
    end
  end

  defp scan_storage(adapter, reader, selector, slice, acc, reduce) do
    Reader.scan(adapter, reader, selector, acc, fn rows, value ->
      with {:ok, bundles} <- load_page(adapter, reader, rows, slice) do
        apply_batch(bundles, value, reduce)
      end
    end)
  end

  defp apply_batch(bundles, value, reduce) do
    Enum.reduce_while(bundles, {:cont, value}, fn bundle, {:cont, acc} ->
      {control, _} = result = reduce.(%{bundle: bundle, calendar: nil, pricing: %{}}, acc)
      {control, result}
    end)
  end

  defp load_page(_adapter, _reader, [], _slice), do: {:ok, []}
  defp load_page(adapter, reader, rows, slice), do: Reader.load(adapter, reader, rows, slice)

  defp collect_page(projected, {tree, facets, version}, query, after_key) do
    matches = options(projected, query, query.window)
    facets = add_facets(facets, projected.bundle, matches)

    {tree, version} =
      Enum.reduce(matches, {tree, version}, fn entry, {tree, version} ->
        key = sort_key(entry, query.sort)

        tree =
          if is_nil(after_key) or key > after_key,
            do: insert_bounded(tree, key, entry, query.limit + 1),
            else: tree

        # A deterministic set fingerprint lets other nodes resume the same
        # results even after unrelated writes or a projection rebuild.
        identity =
          {entry.resource_id, entry.rate_plan_id, entry.revision, entry.rate_plan_version}

        digest = :crypto.hash(:sha256, :erlang.term_to_binary(identity))
        {tree, :crypto.exor(version, digest)}
      end)

    {:cont, {tree, facets, version}}
  end

  defp add_facets(facets, _, []), do: facets
  defp add_facets(facets, _, _) when map_size(facets) == 0, do: facets

  # Each bundle appears once. Deduplicate only within this resource to keep
  # counters proportional to the number of facet values, not the fleet size.
  defp add_facets(facets, bundle, matches) do
    plans = MapSet.new(matches, &{&1.rate_plan_id, &1.rate_plan_version})

    values =
      for plan <- bundle.rate_plans,
          MapSet.member?(plans, {plan.id, plan.version}),
          attrs = Query.attributes(bundle.resource.attributes, plan.attributes),
          field <- Map.keys(facets),
          value <- List.wrap(attrs[field]),
          into: MapSet.new(),
          do: {field, value}

    Enum.reduce(values, facets, fn {key, value}, counts ->
      Map.update!(counts, key, &Map.update(&1, value, 1, fn n -> n + 1 end))
    end)
  end

  defp insert_bounded(tree, key, entry, limit) do
    if :gb_trees.size(tree) < limit do
      :gb_trees.enter(key, entry, tree)
    else
      {largest, _} = :gb_trees.largest(tree)

      if key < largest do
        :gb_trees.enter(key, entry, :gb_trees.delete(largest, tree))
      else
        tree
      end
    end
  end

  defp sort_key(entry, :total) do
    case entry.total do
      %{currency: currency, amount: amount} ->
        {0, currency, amount, entry.resource_id, entry.rate_plan_id}

      nil ->
        {1, "", 0, entry.resource_id, entry.rate_plan_id}
    end
  end

  defp sort_key(entry, :id),
    do: {if(entry.total, do: 0, else: 1), entry.resource_id, entry.rate_plan_id}

  defp build_page(query, {tree, facets, source, as_of, version}) do
    {selected, remainder} = tree |> :gb_trees.to_list() |> Enum.split(query.limit)

    {entries, quote_required} =
      selected
      |> Enum.map(&elem(&1, 1))
      |> Enum.split_with(&(is_nil(query.window) || &1.total))

    next_cursor =
      case remainder do
        [] -> nil
        _ -> encode_cursor(query, source, version, List.last(selected) |> elem(0))
      end

    %{
      entries: entries,
      quote_required: quote_required,
      next_cursor: next_cursor,
      facets: facets,
      source: source,
      as_of: as_of
    }
  end

  defp options(%{bundle: %{resource: resource} = bundle}, query, nil) do
    allowed = allowed_plans(query.pairs, resource.id)

    if allowed != nil and resource.active and resource.capacity >= query.party_size do
      for plan <- eligible_plans(bundle, allowed, query) do
        %{
          resource_id: resource.id,
          rate_plan_id: plan.id,
          rate_plan_version: plan.version,
          revision: resource.revision,
          window: nil,
          total: nil,
          lines: [],
          missing: []
        }
      end
    else
      []
    end
  end

  defp options(
         %{bundle: %Bundle{resource: resource, allocations: allocations}} = projected,
         query,
         window
       ) do
    allowed = allowed_plans(query.pairs, resource.id)
    opts = if projected.calendar, do: [calendar: projected.calendar], else: []

    with true <- allowed != nil and resource.active and resource.capacity >= query.party_size,
         [_ | _] = plans <- eligible_plans(projected.bundle, allowed, query),
         {:ok, window} <- Request.resolve(window, resource),
         {:ok, _occupied} <-
           Availability.check(resource, window, allocations, query.party_size, query.now, opts) do
      Enum.flat_map(plans, &price_option(projected, query, window, &1))
    else
      _ -> []
    end
  end

  defp eligible_plans(bundle, allowed, query) do
    bundle.rate_plans
    |> latest_plans()
    |> Enum.filter(&eligible_plan?(&1, allowed, bundle.resource.attributes, query))
  end

  defp eligible_plan?(plan, allowed, attributes, query) do
    (allowed == :all or MapSet.member?(allowed, plan.id)) and
      Query.matches_filters?(attributes, plan.attributes, query.filters) and
      Selection.member?(query.scope, plan.resource_id, plan.id)
  end

  defp price_option(%{bundle: %{resource: resource}} = projected, query, window, plan) do
    opts = [pricing: Map.get(projected.pricing, {plan.id, plan.version}), extras: query.extras]

    with {:ok, %{total: total} = quote} <-
           Pricing.quote(plan, resource, window, query.party_size, opts),
         true <- within_budget?(total, query, plan.currency) do
      [
        %{
          resource_id: resource.id,
          rate_plan_id: plan.id,
          rate_plan_version: plan.version,
          revision: resource.revision,
          window: window,
          total: total,
          lines: quote.lines,
          missing: quote.missing
        }
      ]
    else
      _ -> []
    end
  end

  @doc false
  @spec latest_plans(list()) :: list()
  def latest_plans([_] = plans), do: plans

  def latest_plans(plans) do
    Enum.reduce(plans, %{}, fn plan, acc ->
      Map.update(acc, plan.id, plan, &latest_plan(&1, plan))
    end)
    |> Map.values()
  end

  defp latest_plan(previous, current) when current.version > previous.version, do: current
  defp latest_plan(previous, _current), do: previous

  defp allowed_plans(:all, _id), do: :all
  defp allowed_plans(pairs, id), do: Map.get(pairs, id)

  defp within_budget?(total, query, currency) do
    meets_limit?(total, query.min_total, currency, &Kernel.>=/2) and
      meets_limit?(total, query.max_total, currency, &Kernel.<=/2)
  end

  defp meets_limit?(_, nil, _, _), do: true
  defp meets_limit?(nil, %{currency: currency}, currency, _), do: true

  defp meets_limit?(
         %{amount: price, currency: currency},
         %{amount: limit, currency: currency},
         currency,
         compare
       ),
       do: compare.(price, limit)

  defp meets_limit?(_, _, _, _), do: false

  defp alternative_options(engine, query, offsets) do
    {earliest, latest} = Enum.min_max([0 | offsets])
    # Shifts are applied in each resource's local time zone. Leave room for offset changes.
    bounds = Request.bounds(query.window)
    margin = if is_struct(query.window, Window), do: 86_400, else: 0
    earliest_start = DateTime.add(bounds.from, earliest * 86_400 - margin, :second)

    window = %Window{
      from: Window.Bands.later(earliest_start, query.now),
      to: DateTime.add(bounds.to, latest * 86_400 + margin, :second)
    }

    reduce = fn projected, found ->
      result = collect_alternatives(projected, query, offsets, found)
      {:cont, result}
    end

    if DateTime.before?(window.from, window.to) do
      read_alternatives(engine, %{query | alternatives?: true}, window, reduce, offsets)
    else
      {:ok, []}
    end
  end

  defp read_alternatives(engine, query, window, reduce, offsets) do
    with {:ok, found, source, as_of, _version} <- run(engine, query, window, %{}, reduce, nil) do
      {:ok,
       offsets
       |> Stream.map(&Map.get(found, &1))
       |> Stream.reject(&is_nil/1)
       |> Stream.uniq_by(&{&1.window.from, &1.window.to})
       |> Stream.map(&%{window: &1.window, entry: &1, source: source, as_of: as_of})
       |> Enum.take(query.limit)}
    end
  end

  defp collect_alternatives(projected, query, offsets, found) do
    Enum.reduce(offsets, found, &collect_offset(projected, query, &1, &2))
  end

  defp collect_offset(projected, query, offset, found) do
    resource = projected.bundle.resource

    with {:ok, window} <- Request.shift(query.window, resource.time_zone, offset),
         %{} = best <- best_option(projected, query, window) do
      Map.update(found, offset, best, &preferred_alternative(best, &1, query.sort))
    else
      _ -> found
    end
  end

  defp best_option(projected, query, window) do
    projected
    |> options(query, window)
    |> Stream.filter(& &1.total)
    |> Enum.min_by(&alternative_key(&1, query.sort), fn -> nil end)
  end

  defp preferred_alternative(best, current, sort) do
    if alternative_key(best, sort) < alternative_key(current, sort), do: best, else: current
  end

  defp alternative_key(entry, sort),
    do: {sort_key(entry, sort), DateTime.to_unix(entry.window.from, :microsecond)}

  # Public cursors carry only scalar data. Rebuild the clock from a UTC instant.
  defp encode_cursor(query, source, version, key) do
    [
      @cursor_version,
      Base.encode64(query.fingerprint),
      source,
      Base.encode64(version),
      Tuple.to_list(key),
      DateTime.to_unix(query.now, :microsecond)
    ]
    |> JSON.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp decode_cursor(%Query{cursor: nil}), do: {:ok, nil}

  defp decode_cursor(%Query{cursor: encoded} = query)
       when is_binary(encoded) and byte_size(encoded) <= 8192 do
    fingerprint = Base.encode64(query.fingerprint)

    with {:ok, binary} <- Base.url_decode64(encoded, padding: false),
         {:ok, [@cursor_version, ^fingerprint, source, version, key, time]} <- JSON.decode(binary),
         true <- is_binary(version) and is_integer(time),
         {:ok, version} <- Base.decode64(version),
         {:ok, source} <- cursor_source(source, version),
         true <- valid_key?(query.sort, key),
         {:ok, now} <- DateTime.from_unix(time, :microsecond) do
      {:ok, %{source: source, version: version, key: List.to_tuple(key), now: now}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_query), do: {:error, :invalid_cursor}

  defp cursor_source("storage", <<_::256>>), do: {:ok, :storage}
  defp cursor_source("index", <<_::256>>), do: {:ok, :index}
  defp cursor_source(_, _), do: :error

  defp valid_key?(:id, [rank, resource, plan]),
    do: rank in [0, 1] and Command.valid_id?(resource) and Command.valid_id?(plan)

  defp valid_key?(:total, [rank, currency, amount, resource, plan]),
    do:
      is_binary(currency) and is_integer(amount) and amount >= 0 and
        valid_key?(:id, [rank, resource, plan])

  defp valid_key?(_, _), do: false

  defp apply_cursor(query, nil), do: query
  defp apply_cursor(query, %{now: now}), do: %{query | now: now}
end
