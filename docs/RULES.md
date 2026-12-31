# Resource schedules and ETS retention

[README](../README.md) · [Runnable example](../examples/engine_rules.exs) · [Dates and pricing](PRICING.md)

A resource owns its booking rules. Each rate plan defines how to charge
for that resource. The engine selects storage, limits searches and controls
the local ETS index. Boats, cars and rooms can use the same engine.

## Project a record into Reservo

Implement `@behaviour Reservo.Resource` on a struct and pass the struct
directly. For an existing schema use a separate module and pass
`{MyApp.BoatResource, boat}`. The host chooses the module. Each callback
reads only the supplied record. `attributes/1` is optional.

```elixir
defmodule MyApp.BoatResource do
  @behaviour Reservo.Resource

  @impl true
  def capacity(boat), do: boat.guest_capacity

  @impl true
  def time_zone(boat), do: boat.port_time_zone

  @impl true
  def attributes(boat) do
    %{"type" => boat.type, "cabins" => boat.cabins, "equipment" => boat.equipment}
  end

  @impl true
  def rules(boat) do
    %{
      check_in_time: boat.check_in_time,
      check_out_time: boat.check_out_time,
      allowed_start_days: boat.check_in_days,
      allowed_end_days: boat.check_out_days,
      minimum_nights: boat.minimum_nights,
      minimum_notice_days: boat.minimum_notice_days,
      maximum_advance_months: boat.advance_months,
      seasons: boat.seasons
    }
  end
end
```

Omit optional keys for unrestricted values. A seasonal override such as
`%{from: ~D[2027-08-01], to: ~D[2027-09-01], rules: %{minimum_nights: 7, allowed_start_days: [6]}}`
applies to August arrivals. It changes only the listed fields. The local
arrival date selects the rules for both endpoints. Intervals include `from`
and exclude `to`. Seasons cannot overlap or override validity dates,
advance limits, preparation or turnaround.

```elixir
engine = Reservo.new(
  repo: MyApp.Repo,
  allowed_filters: ["type", "equipment", "cabins", "year"],
  max_search_days: 90,
  index: [
    time_zone: "Europe/Rome",
    history_days: 0,
    horizon_months: 6,
    active_only: true,
    fields: ["type", "equipment", "cabins"],
    schedule: true,
    cache_prices: true,
    interval: 30_000,
    max_age: 120_000
  ]
)

{:ok, _} = Reservo.register_resource(engine, {MyApp.BoatResource, boat}, id: "stella")
{:ok, _} = Reservo.put_rate_plan(engine, "stella", "standard", %{
  currency: "EUR", unit: :week, weekly_pricing: :period_start, amount: 300_000,
  extras: [%{id: "skipper", amount: 100_000, unit: :week, required: true}]
})
```

The callbacks run at registration and update. Storage and ETS use the
validated fields. To replace a projection, submit the entire updated record
with `Reservo.update_resource(engine, "stella", current_revision, {MyApp.BoatResource, boat})`.
Use `activate_resource` and `deactivate_resource` to open and close sales.
The `Reservo.Bookable` protocol and `%Reservo.Resource.Input{}` remain
available for hosts that already supply a projection.

When upgrading, move engine `rules` to the resource, and `default_unit`
and `weekly_pricing` to `unit` and `weekly_pricing` on each plan.
For PostgreSQL, apply the [initial migration](../README.md#postgresql).
The same resource can have several plans and shares a single calendar.

## Choose a window for ETS

Supervise `{Reservo.Index, engine: engine}` after the repository. Omit
`index` for storage reads or use `index: true` for the defaults. The default
PostgreSQL identity derives from the repo and prefix. Use a stable `id` for
custom adapters with volatile connection options. Give independent indexes
distinct names. Child settings override matching engine index options.

| Index option | Default | Effect |
|---|---|---|
| `time_zone` | `"Etc/UTC"` | Defines today and midnight for cache refresh. Each resource keeps its own booking time zone. |
| `history_days` | `0` | Keep today and this many prior local days. Zero still includes the whole current day. |
| `horizon_days` or `horizon_months` | `400` days | Supply one positive value. The upper boundary is the start of today shifted by that many days or calendar months. |
| `active_only` | `true` | Omit inactive resources. Setting it to false retains them while sales remain closed. |
| `cache_prices` | `true` | Prepare seasonal price bitmaps. False computes prices on demand from the retained plans. |
| `schedule` | `true` | Index local days, lengths of stay and clock times. False defers these checks to each candidate. |
| `fields` | `allowed_filters` or `:all` | Index selected attribute names, `:all` or `[]`. Other allowed fields are checked on candidates. |
| `interval` | `30_000` | Milliseconds between inventory reconciliations. Local events also trigger targeted updates. |
| `max_age` | Greater of `120_000` and twice `interval` | Maximum age of the last reconciliation in milliseconds. Older snapshots fall back to storage. |

For a Rome index on 31 August, `horizon_months: 6` ends at local midnight
on the last day of February. Refreshes follow local midnight across daylight
saving changes. While a new generation builds, reads can use the previous
generation only within its valid coverage and freshness limits.

- Only overlapping rule and price seasons are needed. Occupations crossing
  either boundary still block their covered portions, including preparation
  and turnaround. History stays in the database.
- A resource whose `available_from` or `available_until` puts its whole
  validity outside the window retains only an ID, revision and time zone
  for reconciliation. A resource without those dates remains eligible
  even if it has no future bookings. An incompatible search time never
  evicts a resource.
- A search outside coverage reads storage. To limit **sales** to six months,
  set `maximum_advance_months: 6` on each relevant resource. The complete
  stay must fit before the local boundary. A checkout exactly at midnight
  on that boundary is valid. Estimates and confirmations enforce this rule
  even when ETS is disabled.
- Inspect `Reservo.Index.status(engine.index)` for `coverage`, `retention`,
  `ready?`, `resource_count`, `omitted_count` and `bytes`. During refresh
  the byte count includes the staging tables. A cold or stale index,
  pending changes and reads inside a host transaction use storage.

## Search by local date and time

```elixir
dates = %{from: arrival_date, to: Date.add(arrival_date, 7)}
params = %{
  window: Map.put(dates, :check_in_time, "14:05"),
  party_size: 4,
  filters: %{"cabins" => {:gte, 3}, "equipment" => {:contains_all, ["wifi", "gps"]}}
}

{:ok, page} = Reservo.search(engine, authorized_pairs, params)
```

Build `authorized_pairs` from the caller's permitted resource and plan IDs.
Pass dates alone to use each resource's hours, specify either or both local
times, or supply two exact timestamps. Resources with free hours can accept
a requested time. A fixed hour must match. A missing hour with no rule uses
midnight. Check the returned `window`, `rate_plan_version` and `total` when
confirming. The write checks the current rules, calendar and price in storage.

ETS can narrow candidates before reading full projections. Grouping by
weekdays and nights is independent of the number of distinct check-in
minutes. Small authorized selections and inventories with over 128 calendar
groups skip the day grouping step. Clock lookup still applies. PostgreSQL
prefilters on the possible hours across seasons. Flexible dates are checked
individually because a neighboring date can use different rules.

Set `allowed_filters` to restrict query keys. An empty list disables
attribute filters. Attribute names are strings and a plan can override a
resource attribute. Supported predicates include equality, `{:in, values}`,
numeric `{:gte, minimum}` and `{:lte, maximum}`, and `{:contains_all, tags}`.
The default `max_search_days` is 3,660 days. Flexible searches allow at most
31 extra days on either side. These limits control query size.
