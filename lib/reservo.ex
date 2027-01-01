defmodule Reservo do
  @moduledoc """
  Resource booking, pricing and search for Elixir applications.

  Construct an engine with `new/1` and configure storage on the server. An
  application authorizes each operation and, when searching, supplies the
  permitted resource and rate plan pairs. Each successful write returns a
  receipt with the persisted result and the events for that command.
  """

  alias Reservo.{Bookings, Catalog, Engine, Event, Events, Search}
  alias Reservo.Storage.{Postgres, Receipt}

  @type result(value) :: {:ok, value} | {:error, atom()}
  @type option_map :: map() | keyword()
  @type id :: Reservo.Storage.id()

  @doc """
  Creates an engine. The default adapter uses the supplied Ecto repository.

  Booking schedules belong to individual records implementing `Reservo.Resource`
  or `Reservo.Bookable`. Billing units and weekly pricing belong to rate plans.
  Set `index: [fields: ["type"], schedule: true]` and supervise `Reservo.Index`
  to index attributes and booking schedules. `max_search_days:` defaults to 3660.

  Events stay local by default. To share them across connected nodes, pass
  `cluster: {Group, MyApp.Groups}` and supervise `Reservo.Cluster`. Use the same
  stable `:id` on all nodes sharing an inventory, even if adapter options differ.
  """
  @spec new(keyword()) :: Engine.t()
  def new(opts) when is_list(opts) do
    if Enum.any?([:rules, :default_unit, :weekly_pricing], &Keyword.has_key?(opts, &1)) do
      raise ArgumentError, "set rules on each resource and unit/weekly_pricing on each rate plan"
    end

    storage =
      Keyword.get_lazy(opts, :storage, fn ->
        {Postgres, Keyword.take(opts, [:repo, :prefix, :timeout, :snapshot_timeout])}
      end)

    {adapter, _} = validate_storage!(storage)
    Code.ensure_loaded!(adapter)
    id = Keyword.get_lazy(opts, :id, fn -> storage_id(storage) end)
    {index, index_options} = index_config(Keyword.get(opts, :index), id)
    max_days = Keyword.get(opts, :max_search_days, 3660)
    filters = Keyword.get(opts, :allowed_filters)

    if is_integer(max_days) and max_days > 0 and
         (is_nil(filters) or (is_list(filters) and Enum.all?(filters, &is_binary/1))) do
      %Engine{
        id: id,
        storage: storage,
        cluster: Reservo.Cluster.config!(Keyword.get(opts, :cluster, :local)),
        index: index,
        index_options: index_options,
        dispatch: Keyword.get(opts, :dispatch, :automatic),
        allowed_filters: filters,
        max_search_days: max_days
      }
    else
      raise ArgumentError, "invalid search limit or filters"
    end
  end

  defp validate_storage!({Postgres, settings} = storage) when is_list(settings) do
    if not is_atom(Keyword.get(settings, :repo)) or is_nil(Keyword.get(settings, :repo)),
      do: raise(ArgumentError, "the default adapter requires an Ecto repo")

    storage
  end

  defp validate_storage!({adapter, _} = storage) when is_atom(adapter), do: storage

  defp validate_storage!(_),
    do: raise(ArgumentError, "storage must be an {adapter, config} tuple")

  defp storage_id({Postgres, settings}),
    do: {Postgres, Keyword.fetch!(settings, :repo), Keyword.get(settings, :prefix, "public")}

  defp storage_id(storage),
    do: {:reservo, :crypto.hash(:sha256, :erlang.term_to_binary(storage, [:deterministic]))}

  defp index_config(true, id), do: {id, []}
  defp index_config(false, _), do: {nil, []}

  defp index_config(options, id) when is_list(options) do
    options =
      Keyword.validate!(options, [
        :name,
        :fields,
        :schedule,
        :interval,
        :max_age,
        :horizon_days,
        :horizon_months,
        :history_days,
        :time_zone,
        :active_only,
        :cache_prices
      ])

    {Keyword.get(options, :name, id), Keyword.delete(options, :name)}
  end

  defp index_config(key, _), do: {key, []}

  @doc """
  Registers one resource. Pass a struct implementing `Reservo.Resource`, an
  explicit `{module, record}` pair, or a `Reservo.Bookable` value such as
  `Reservo.Resource.Input`. Supply a stable resource ID with `id:`.
  """
  @spec register_resource(Engine.t(), term(), option_map()) :: result(Receipt.t())
  def register_resource(engine, value, opts \\ []),
    do: Catalog.register(engine, value, Map.new(opts))

  @doc """
  Replaces booking properties if the supplied resource revision still matches.
  Pass the complete record in the same form as registration. Its rules
  replace the previous schedule. Activation is managed separately.
  """
  @spec update_resource(Engine.t(), id(), pos_integer(), term(), option_map()) ::
          result(Receipt.t())
  def update_resource(engine, id, revision, value, opts \\ []),
    do: Catalog.update(engine, id, revision, value, Map.new(opts))

  @doc "Takes a resource out of search and future bookings while keeping its calendar history."
  @spec deactivate_resource(Engine.t(), id(), pos_integer(), option_map()) :: result(Receipt.t())
  def deactivate_resource(engine, id, revision, opts \\ []),
    do: Catalog.set_active(engine, id, revision, false, Map.new(opts))

  @doc "Reopens a resource under its stored schedule, rates and existing allocations."
  @spec activate_resource(Engine.t(), id(), pos_integer(), option_map()) :: result(Receipt.t())
  def activate_resource(engine, id, revision, opts \\ []),
    do: Catalog.set_active(engine, id, revision, true, Map.new(opts))

  @doc "Reads a resource from the authoritative storage adapter."
  @spec get_resource(Engine.t(), id()) :: result(Reservo.Resource.t())
  def get_resource(engine, id), do: fetch(engine, {:resource, id})

  @doc "Saves the next version of a rate plan, including optional seasons and extras."
  @spec put_rate_plan(Engine.t(), id(), id(), map(), option_map()) :: result(Receipt.t())
  def put_rate_plan(engine, resource_id, rate_plan_id, attrs, opts \\ []),
    do: Catalog.put_rate_plan(engine, resource_id, rate_plan_id, attrs, Map.new(opts))

  @doc "Calculates a quote for a bookable window using the latest stored inputs."
  @spec estimate(Engine.t(), map()) :: result(map())
  def estimate(engine, attrs) when is_map(attrs) do
    case Map.get(attrs, :now, DateTime.utc_now()) do
      %DateTime{} = now -> read(engine, &Bookings.estimate(&1, &2, attrs, now))
      _ -> {:error, :invalid_query}
    end
  end

  @doc "Returns whether the resource can be booked for the supplied window."
  @spec availability(Engine.t(), id(), Reservo.Window.t() | map(), option_map()) :: result(map())
  def availability(engine, id, window, opts \\ []),
    do:
      read_resource(engine, id, &Reservo.Calendar.availability(&1, &2, id, window, Map.new(opts)))

  @doc "Lists occupied intervals that intersect the requested window."
  @spec calendar(Engine.t(), id(), Reservo.Window.t() | map()) :: result(map())
  def calendar(engine, id, window),
    do: read_resource(engine, id, &Reservo.Calendar.view(&1, &2, id, window))

  @doc """
  Searches authorized resource and rate plan pairs for a time window.

  Pass two dates in `window` to resolve local check-in and checkout per resource.
  Exact instants must satisfy the same schedule. Attribute predicates support
  equality, `:in`, `:gte`, `:lte`, inclusive `{:between, low, high}`, `:contains_all`
  and `:contains_any`. Use `min_total` and `max_total` in the same currency.
  Pass `facets: ["kind"]` to count matching resources before pagination.
  """
  @spec search(Engine.t(), Search.selection(), map()) :: result(map())
  defdelegate search(engine, selection, query), to: Search

  @doc "Lists active authorized offers without dates or price estimates. Facets count distinct resources."
  @spec catalog(Engine.t(), Search.selection(), map()) :: result(Search.page())
  def catalog(engine, selection, params \\ %{}), do: Search.catalog(engine, selection, params)

  @doc "Returns whether at least one authorized pair satisfies the query."
  @spec any_available?(Engine.t(), Search.selection(), map()) :: result(boolean())
  defdelegate any_available?(engine, selection, query), to: Search

  @doc "Searches nearby dates within the caller's explicit flexibility."
  @spec alternatives(Engine.t(), Search.selection(), map()) :: result(list())
  defdelegate alternatives(engine, selection, query), to: Search

  @doc "Lists manual blocks including their IDs, ordered by start time."
  @spec list_blocks(Engine.t(), id(), Reservo.Window.t() | map()) :: result(list())
  def list_blocks(engine, id, window) do
    with {:ok, view} <- calendar(engine, id, window), do: {:ok, view.blocks}
  end

  @doc "Returns current booking versions overlapping an exact period, including held, expired and cancelled records."
  @spec list_bookings(Engine.t(), id(), Reservo.Window.t() | map()) ::
          result([Reservo.Booking.t()])
  def list_bookings(engine, id, window) do
    with {:ok, window} <- Reservo.Window.cast(window),
         {:ok, records} <- read_resource(engine, id, & &1.fetch(&2, {:bookings, id, window})) do
      now = DateTime.utc_now()

      {:ok,
       records
       |> Enum.map(&Reservo.Booking.current(&1, now))
       |> Enum.sort_by(&{DateTime.to_unix(&1.window.from, :microsecond), &1.id})}
    end
  end

  @doc "Holds a quoted interval until `expires_at`, a future DateTime no later than its start. Use `cancel/4` to release early."
  @spec hold(Engine.t(), map()) :: result(Receipt.t())
  defdelegate hold(engine, attrs), to: Bookings

  @doc "Confirms a live hold at its reserved price and allocation. Retry with the same command ID."
  @spec confirm_hold(Engine.t(), id(), pos_integer(), option_map()) :: result(Receipt.t())
  def confirm_hold(engine, id, version, opts \\ []),
    do: Bookings.confirm_hold(engine, id, version, Map.new(opts))

  @doc "Occupies the exact supplied interval for a manual block."
  @spec block(Engine.t(), id(), Reservo.Window.t() | map(), option_map()) :: result(Receipt.t())
  def block(engine, id, window, opts \\ []),
    do: Reservo.Calendar.block(engine, id, window, Map.new(opts))

  @doc "Releases a manual block."
  @spec unblock(Engine.t(), id(), option_map()) :: result(Receipt.t())
  def unblock(engine, id, opts \\ []), do: Reservo.Calendar.unblock(engine, id, Map.new(opts))

  @doc """
  Confirms a reservation using current database data. Pass `resource_id`,
  `window`, `party_size` and a `rate_plan_id` or an authorized `agreed_total`.
  Preserve the caller and command IDs across retries.
  """
  @spec confirm(Engine.t(), map()) :: result(Receipt.t())
  defdelegate confirm(engine, attrs), to: Bookings

  @doc """
  Updates a reservation atomically. Supply at least one change to the window,
  resource, party size, extras or price. Omitted dates keep the booked window.
  For unchanged resource and times, only capacity and pricing are checked.
  The host may authorize `operator_transfer: true` for a replacement resource
  during an ongoing rental. It keeps the original booking dates and checks
  the remaining occupation, schedule, capacity and price on the replacement.
  """
  @spec reschedule(Engine.t(), id(), pos_integer(), map()) :: result(Receipt.t())
  defdelegate reschedule(engine, id, version, attrs), to: Bookings

  @doc "Cancels a reservation and releases its allocation."
  @spec cancel(Engine.t(), id(), pos_integer(), option_map()) :: result(Receipt.t())
  def cancel(engine, id, version, opts \\ []),
    do: Bookings.cancel(engine, id, version, Map.new(opts))

  @doc "Fetches a reservation in its current state."
  @spec get_booking(Engine.t(), id()) :: result(Reservo.Booking.t())
  def get_booking(engine, id) do
    with {:ok, booking} <- fetch(engine, {:booking, id}),
         do: {:ok, Reservo.Booking.current(booking, DateTime.utc_now())}
  end

  @doc "Recovers the receipt for a command whose outcome may be unknown."
  @spec get_receipt(Engine.t(), id(), id()) :: result(Receipt.t())
  def get_receipt(engine, caller_id, command_id),
    do: fetch(engine, {:command, caller_id, command_id})

  @type topic :: {:resource | :booking, id()}

  @doc "Subscribes the current process to revision updates for a resource or booking."
  @spec subscribe(Engine.t(), topic()) :: :ok | {:error, :invalid_topic}
  defdelegate subscribe(engine, topic), to: Events

  @doc "Removes the current process's subscription."
  @spec unsubscribe(Engine.t(), topic()) :: :ok
  defdelegate unsubscribe(engine, topic), to: Events

  @doc """
  Dispatches a committed event locally and to the configured cluster.

  In a host transaction call this only after the outer commit succeeds, once
  for each event in a new receipt. Replayed commands need no dispatch.
  """
  @spec dispatch(Engine.t(), Event.t()) ::
          :ok | {:error, :uncommitted_event | :unsupported_event_version | :invalid_event}
  def dispatch(%Engine{} = engine, event) do
    if Engine.in_transaction?(engine),
      do: {:error, :uncommitted_event},
      else: Events.dispatch(engine, event)
  end

  defp fetch(engine, key) do
    if key |> Tuple.to_list() |> tl() |> Enum.all?(&Reservo.Command.valid_id?/1),
      do: read(engine, & &1.fetch(&2, key)),
      else: {:error, :invalid_id}
  end

  defp read_resource(engine, id, operation) do
    if Reservo.Command.valid_id?(id), do: read(engine, operation), else: {:error, :invalid_id}
  end

  defp read(%Engine{storage: {adapter, store}}, operation),
    do: adapter.snapshot(store, &operation.(adapter, &1))
end
