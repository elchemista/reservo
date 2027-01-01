![Reservo — a catamaran, a coastal hotel and a rental car sharing one booking engine](docs/assets/reservo.webp)

> [!WARNING]
> **Reservo 0.1.0 is still in active development. It is not ready for production.**
> The API, PostgreSQL schema and stored data formats may change without a migration path.
> Use a disposable database for evaluation.

<div align="center">

[![Development version](https://img.shields.io/badge/version-0.1.0-ff8069?style=flat-square)](mix.exs)
[![Elixir](https://img.shields.io/badge/Elixir-1.20-7055aa?style=flat-square&logo=elixir)](mix.exs)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18-32648a?style=flat-square&logo=postgresql&logoColor=white)](lib/reservo/storage/postgres.ex)
[![ExUnit](https://img.shields.io/badge/ExUnit-PostgreSQL%20tests-087f78?style=flat-square)](test/reservo/postgres_test.exs)
[![Credo](https://img.shields.io/badge/Credo-strict-087f78?style=flat-square)](#checks)
[![Dialyzer](https://img.shields.io/badge/Dialyzer-type%20checks-7055aa?style=flat-square)](#checks)
[![Quality](https://github.com/elchemista/reservo/actions/workflows/quality.yml/badge.svg?branch=main)](https://github.com/elchemista/reservo/actions/workflows/quality.yml)

**[Try it](#quick-start) · [PostgreSQL](#postgresql) · [Search](#search) · [Booking API](#booking-api) · [Clustering](#run-on-multiple-nodes) · [Benchmarks](#benchmarks) · [Guides](#guides)**

</div>

# Reservo

**One calendar per resource, as many offers as you need.** Reservo is an Elixir/OTP library for finding availability, calculating a price and reserving an exclusive resource. It runs inside your application.

Imagine a catamaran offered through a marina, a hotel and a direct booking site. Each channel can show a different price. When one confirms Saturday's charter, all three share the same occupied interval. PostgreSQL enforces this even if two servers try to book the boat at the same time.

| What you need | How Reservo handles it |
| --- | --- |
| Different schedules | Each boat, car or room has its own time zone, arrival days, hours, buffers and seasonal rules. |
| A price you can explain | Quotes contain line items, required extras and any missing prices. Amounts use integer minor units. |
| Fast discovery | An optional compressed ETS index narrows candidates by attributes and schedules. Calendar and price bitmaps speed up repeated checks. |
| Safe writes | The shared storage adapter checks revisions and commits the booking and receipt together. PostgreSQL also enforces an exclusion constraint on occupied intervals. |
| Multiple nodes | [Group](#run-on-multiple-nodes) forwards committed changes to local subscribers and ETS indexes. A periodic storage check repairs missed updates. |
| Your own data model | Implement `Reservo.Resource` or `Reservo.Bookable`. Keep customer records, permissions, payments and notifications in your app. |
| Another database | Implement the five callbacks of `Reservo.Storage` and run the [adapter contract tests](docs/STORAGE.md#5-prova-di-conformità-per-ogni-adapter). Memory is included for examples and tests. |

## Quick start

From a checkout, run a complete booking without a database.

```sh
mix deps.get
mix run examples/booking_flow.exs
```

Or start `iex -S mix` and run the following three blocks in order. The [full example](examples/booking_flow.exs) also checks retries and overlapping bookings.

### 1. Register a resource and two offers

```elixir
alias Reservo.{Resource.Input, Storage.Memory}

{:ok, store} = Memory.start_link()
engine = Reservo.new(storage: {Memory, store})

boat = %Input{
  capacity: 8,
  time_zone: "Europe/Rome",
  rules: %{
    allowed_start_days: [6],
    check_in_time: ~T[15:00:00],
    check_out_time: ~T[10:00:00],
    minimum_nights: 7
  },
  attributes: %{
    "kind" => "catamaran", "port" => "sorrento",
    "cabins" => 3, "equipment" => ["gps", "wifi"]
  }
}

{:ok, _} = Reservo.register_resource(engine, boat, id: "luna")

basic = %{currency: "EUR", unit: :week, amount: 140_000}
skipper = %{id: "skipper", amount: 30_000, unit: :week}
plus = Map.merge(basic, %{amount: 160_000, extras: [skipper]})

{:ok, _} = Reservo.put_rate_plan(engine, "luna", "basic", basic)
{:ok, _} = Reservo.put_rate_plan(engine, "luna", "plus", plus)
```

### 2. Find a week with an optional skipper

```elixir
first = Date.utc_today() |> Date.add(14) |> Date.beginning_of_week(:saturday)
pairs = [{"luna", "basic"}, {"luna", "plus"}]

query = %{
  window: %{from: first, to: Date.add(first, 7)},
  party_size: 8,
  filters: %{
    "port" => "sorrento",
    "cabins" => {:gte, 3},
    "equipment" => {:contains_all, ["gps", "wifi"]},
    "offered_extras" => {:contains_all, ["skipper"]}
  },
  max_total: %{amount: 200_000, currency: "EUR"},
  sort: :total
}

{:ok, %{entries: [offer]}} = Reservo.search(engine, pairs, query)
%{amount: 160_000, currency: "EUR"} = offer.total

selected = Map.put(query, :extras, ["skipper"])
{:ok, %{entries: [chosen]}} = Reservo.search(engine, pairs, selected)
%{amount: 190_000, currency: "EUR"} = chosen.total
```

| Customer request | Matching plan | Total |
| --- | --- | ---: |
| Lowest price for the week | Basic | €1,400 |
| The option to add a skipper | Plus | €1,600 |
| Include the skipper in the quote | Plus + skipper | €1,900 |

Reservo derives `"offered_extras"` from the plan. Selecting an optional extra adds its cost. A required extra is always included. Saturday at 15:00 to the following Saturday at 10:00 is **seven nights and one weekly charge**.

### 3. Hold the dates, then confirm

```elixir
request = %{
  resource_id: chosen.resource_id,
  rate_plan_id: chosen.rate_plan_id,
  rate_plan_version: chosen.rate_plan_version,
  expected_total: chosen.total,
  window: chosen.window,
  party_size: selected.party_size,
  extras: selected.extras,
  caller_id: "marina",
  command_id: "order-204-hold",
  expires_at: DateTime.add(DateTime.utc_now(), 900, :second)
}

{:ok, %{result: hold}} = Reservo.hold(engine, request)
{:ok, %{entries: []}} = Reservo.search(engine, pairs, query)

confirm = [caller_id: "marina", command_id: "order-204-confirm"]
{:ok, %{result: booking}} = Reservo.confirm_hold(engine, hold.id, hold.version, confirm)
{:ok, %{replayed?: true}} = Reservo.confirm_hold(engine, hold.id, hold.version, confirm)
{:confirmed, 2} = {booking.status, booking.version}
```

A hold reserves the quoted price and prevents competing bookings until its deadline. On expiry the interval becomes available without a scheduled job. The next allocation reclaims expired rows in its transaction. For immediate confirmation, use `Reservo.confirm/2` with a fresh command ID and omit `expires_at`.

## PostgreSQL

Add the local dependency and the default adapter's dependencies to your host project's `mix.exs`. Reservo is under development. The example assumes sibling checkouts.

```elixir
defp deps do
  [
    {:reservo, path: "../reservo"},
    {:ecto_sql, "~> 3.13"},
    {:postgrex, "~> 0.23"},
    {:jason, "~> 1.4"}
  ]
end
```

Run `mix deps.get` and `mix ecto.gen.migration install_reservo`. Use the single initial migration for 0.1.0. The database needs the `btree_gist` extension or permission to create it.

```elixir
defmodule MyApp.Repo.Migrations.InstallReservo do
  use Ecto.Migration
  alias Reservo.Storage.Postgres.Migrations.V1

  def up, do: V1.up()
  def down, do: V1.down()
end
```

Run `mix ecto.migrate`. Replace the memory setup with `engine = Reservo.new(repo: MyApp.Repo)`. The repository and schema prefix identify the engine by default. Keep the migration and engine prefixes in sync.

For an existing host transaction, set `REPEATABLE READ` or `SERIALIZABLE` before the first query. Dispatch committed events after the outer transaction succeeds. The [host transaction example](examples/host_transaction.exs) shows where to authorize the caller and enqueue a durable job.

## Search

### Browse before choosing dates

```elixir
{:ok, page} =
  Reservo.catalog(engine, pairs, %{
    filters: %{"equipment" => {:contains_any, ["wifi", "radar"]}},
    facets: ["kind", "offered_extras"],
    limit: 16
  })

%{"kind" => %{"catamaran" => 1}} = page.facets
```

The catalog lists active offers and leaves `window` and `total` empty. A dated search checks availability and calculates prices. Facets count **distinct resources** over all matching offers before pagination. A boat with two matching plans counts once for its type.

| Query | Meaning |
| --- | --- |
| `"port" => "sorrento"` | Exact value |
| `"kind" => {:in, ["catamaran", "sailboat"]}` | Any allowed value |
| `"cabins" => {:gte, 3}` or `"length" => {:lte, 14}` | Inclusive numeric bound |
| `"year" => {:between, 2020, 2026}` | Inclusive numeric range |
| `"equipment" => {:contains_all, ["gps", "wifi"]}` | Every requested tag |
| `"offered_extras" => {:contains_any, ["skipper", "guide"]}` | At least one available service |

Use `min_total` and `max_total` in the same currency. Offers missing a price appear in `quote_required` so the caller can flag an unverified budget. Pass `page.next_cursor` back as `cursor` with the same query and selection. A cursor can resume on another node with the same engine identity and matching revisions. If the matching inventory changes, restart from page one on `:invalid_cursor`.

### Restrict offers on the server

Pass authorized `{resource_id, rate_plan_id}` pairs for small selections. For a large inventory, keep host-controlled attributes on each resource and plan. A mandatory selection can narrow the index without sending thousands of IDs.

```elixir
selection = Reservo.Selection.where(%{
  "workspace" => workspace_id,
  "audience" => {:in, ["public", "partner-#{member_id}"]}
})

Reservo.search(engine, selection, query)
```

Derive those values from authenticated membership. Plan attributes take precedence over resource attributes, so protect both at write time. Keep private keys out of `allowed_filters`. Use `:all` only for trusted inventory reads. Authorize every mutation separately.

If a geographic index already exists, implement [`Reservo.Selection.member?/3`](lib/reservo/selection.ex) and pass a pinned snapshot with `Reservo.Selection.new/4`. The callback checks surviving offers before pricing. Keep it local and free of database calls. See the [ETS example](test/reservo/extended_search_test.exs).

## Booking API

| Operation | Purpose |
| --- | --- |
| `register_resource/3`, `update_resource/5` | Project an application record and replace its rules with a revision check. |
| `deactivate_resource/4`, `activate_resource/4` | Close or reopen sales while preserving bookings. |
| `put_rate_plan/5`, `estimate/2` | Version an offer or calculate a current quote without reserving it. |
| `catalog/3`, `search/3`, `any_available?/3` | Browse, price available offers or stop at the first fully priced match. |
| `alternatives/3` | Find nearby dates with `flexibility: %{before_days: 3, after_days: 7}`. |
| `availability/4`, `calendar/3` | Check a resource or inspect exact occupied intervals. |
| `block/4`, `list_blocks/3`, `unblock/3` | Manage manual blocks by ID. |
| `hold/2`, `confirm_hold/4`, `confirm/2` | Protect a quote temporarily, convert a hold or book immediately. |
| `get_booking/2`, `list_bookings/3` | Retrieve one booking or the latest versions overlapping a resource and time range. |
| `reschedule/4`, `cancel/4` | Change or cancel the expected version atomically. |
| `get_receipt/3`, `subscribe/2`, `dispatch/2` | Recover a write, subscribe to revisions and publish committed changes. |

**Correct a guest count.** When the resource and interval are unchanged, Reservo keeps the original allocation, rechecks capacity and recalculates the price. A changed check-in schedule or closed sales do not prevent that correction.

```elixir
{:ok, %{result: amended}} =
  Reservo.reschedule(engine, booking.id, booking.version, %{party_size: 7})

{:ok, [current]} = Reservo.list_bookings(engine, amended.resource_id, amended.window)
{:ok, _} = Reservo.cancel(engine, current.id, current.version)
```

**Replace a broken resource.** For an ongoing rental, an authorized operator can pass `operator_transfer: true` with a different `resource_id` and the appropriate plan. The booking keeps its dates. Reservo checks the replacement's schedule, capacity, price and remaining occupancy including buffers. A conflict leaves the original allocation intact. Keep this option under server control.

**Handle retries.** Keep the same `caller_id`, `command_id` and payload for one logical write, including the original expiry. A retry returns the saved receipt. A different payload under the same key returns `:idempotency_conflict`. After `:commit_unknown` check the receipt before retrying. Refresh a quote after `:price_changed` and check alternatives after `:slot_taken`.

### Subscribe to committed changes

```elixir
topic = {:resource, "luna"}
:ok = Reservo.subscribe(engine, topic)

# After a local write, the subscriber receives the resource revision.
receive do
  {:reservo, _engine_id, ^topic, revision} -> {:changed, revision}
after
  1_000 -> :no_change
end

:ok = Reservo.unsubscribe(engine, topic)
```

Subscriptions use the local OTP Registry. For a durable owner notification, store a job in the same transaction as the booking, deduplicate it by event ID and deliver it after commit. [Event contract](docs/EVENTI.md)

### Run on multiple nodes

**All writers for an inventory must share a store with an atomic `commit/2`.** Two machines can both see a free slot in ETS. The shared store decides which booking succeeds, even when the machines lose contact. Separate Memory processes have separate calendars.

The default is `cluster: :local`. To forward committed changes over Distributed Elixir, add [Group](https://github.com/phoenixframework/group) as `{:group, "~> 0.3.2"}` in your host application. Start these children after your storage client on each connected node.

```elixir
engine = Reservo.new(
  storage: {MyApp.Storage, store},
  id: "fleet-production",
  cluster: {Group, MyApp.Groups},
  index: true
)

children = [
  {Group, name: MyApp.Groups},
  {Reservo.Cluster, engine: engine},
  {Reservo.Index, engine: engine}
]
```

Replace `storage: {MyApp.Storage, store}` with your own adapter configuration or `repo: MyApp.Repo` for PostgreSQL. Share one Group instance across engines. Use the same Group name and shard count on every node. Give each independent inventory a distinct, stable engine ID.

The host connects the nodes. See the [Fly.io setup and two-node checklist](docs/CLUSTER.md) for private DNS discovery, release settings and troubleshooting. Group tracks receivers on connected nodes. Each receiver forwards revisions to its local subscribers and optional ETS index. The index periodically checks storage to repair missed changes. Use `source: :storage` for current results. Only a successful hold or confirmation reserves the interval.

Standalone writes publish automatically. With `dispatch: :deferred` or a host transaction, call `Reservo.dispatch/2` once per new event after the outer commit. Skip replayed receipts. For durable delivery, [enqueue a job in that transaction](examples/host_transaction.exs).

## Per-resource rules and ETS

A [resource behaviour](lib/reservo/resource.ex) maps your record into capacity, time zone, rules and searchable attributes. Pass `{MyApp.BoatResource, boat}` to `register_resource/3` or implement the [protocol](lib/reservo/bookable.ex) on your struct. The same engine can bill a room by night, a car by elapsed hour and a boat by week.

```elixir
engine = Reservo.new(
  repo: MyApp.Repo,
  allowed_filters: ~w(kind port cabins equipment offered_extras),
  index: [
    time_zone: "Europe/Rome",
    history_days: 0,
    horizon_months: 6,
    fields: ~w(workspace audience kind port cabins equipment offered_extras),
    schedule: true,
    cache_prices: true
  ]
)

children = [MyApp.Repo, {Reservo.Index, engine: engine}]
```

Supervise those children in order. The local index uses compressed, protected ETS tables. It refreshes changed resources after local events and periodically reconciles their revisions with storage. The configured window rolls at local midnight. Set `maximum_advance_months` on a resource to impose a separate sales deadline.

Search falls back to storage while the index warms up, when a known write is pending, or outside coverage. Use `source: :storage` for an authoritative search. Other nodes can lag until reconciliation. Booking commands always go through storage.

### Choose the billing unit

| Resource | Billing rule | Example |
| --- | --- | --- |
| Meeting room | `:hour` | Round elapsed time up to an hour within each contiguous price tier. |
| Hotel room | `:night` | Charge the local check-out date minus the check-in date, including across daylight saving changes. |
| Day rental | `:day` | Charge every local date touched by the half-open interval. |
| Charter | `:week` | Use the first day's rate for each started seven-night block, or set `weekly_pricing: :per_night` to prorate. |
| Fixed excursion | `:booking` | Charge once using the start date's rate. |

Seasonal overrides and extra units such as `:person_week` are defined on the plan. Occupancy includes preparation and turnaround buffers, while pricing uses the customer's actual rental interval. See the [pricing guide](docs/PRICING.md) for cross-season examples.

## Benchmarks

One local run with **20,000 synthetic resources**, one flat daily plan per resource, 20 samples per search and 18 BEAM schedulers. Elixir 1.20.5, OTP 29, PostgreSQL 18.7. These timings describe this fixture and machine.

| Dated search | PostgreSQL p50 | Warm ETS p50 | Warm ETS p95 | SQL calls on ETS reads |
| --- | ---: | ---: | ---: | ---: |
| Filter by type, return 10 | 169.81 ms | 33.77 ms | 37.18 ms | 0 |
| Filter by type, return 50 | 158.11 ms | 33.35 ms | 35.93 ms | 0 |
| Partner selection of 100 offers | 7.04 ms | 0.62 ms | 0.77 ms | 0 |

With 16 concurrent clients over 20 rounds, each contested slot produced one booking. Across 320 attempts, **20 succeeded and 300 returned `:slot_taken`**. Repeating the same command yielded 20 original confirmations and 300 replays. All 320 adjacent requests succeeded, with a higher p95 of 160.75 ms due to contention on each resource.

Run the [benchmark suite](docs/BENCHMARK_20K.md) against a dedicated test database. It also measures projection updates, seasonal schedules and memory under different retention settings.

## Checks

For a quick local check run `mix deps.get` and `mix precommit`. Tests that need PostgreSQL skip when `RESERVO_TEST_DATABASE_URL` is missing. Distributed tests require a BEAM started with a long node name.

To reproduce the [quality workflow](.github/workflows/quality.yml), create a disposable PostgreSQL database with permission to create schemas and install `btree_gist`. Run the following from the project root.

```sh
export MIX_ENV=test
export RESERVO_TEST_DATABASE_URL=postgres://localhost/reservo_test
mix deps.get --check-locked
ERL_EPMD_ADDRESS=127.0.0.1 elixir --name reservo_test@127.0.0.1 \
  --erl "-kernel inet_dist_use_interface {127,0,0,1}" -S mix precommit --cover
mix credo --strict
mix dialyzer
```

The full suite checks formatting and compilation, runs ExUnit and enforces **90% overall line coverage**. Open the per-module HTML reports in `cover/` to inspect missed lines. For the two-node cases alone, replace `precommit --cover` with `test --only distributed`. These cases exercise both connected nodes with Group and disconnected nodes with independent PostgreSQL pools.

In a host application's Ecto SQL Sandbox, check out a connection before any queries with `Ecto.Adapters.SQL.Sandbox.checkout(MyApp.Repo, isolation: "REPEATABLE READ")`.

## Guides

| Topic | Start here |
| --- | --- |
| Runnable examples | [Booking and retry](examples/booking_flow.exs) · [Boat and car](examples/basic.exs) · [Schedules](examples/engine_rules.exs) · [Portal filters](examples/portal_filters.exs) |
| Rules and pricing | [Schedules and retention](docs/RULES.md) · [Pricing and extras](docs/PRICING.md) |
| Clustering | [Fly.io setup, failure recovery and verification](docs/CLUSTER.md) · [Two-node tests](test/reservo/cluster_test.exs) |
| Storage and notifications | [Adapter contracts](docs/STORAGE.md) · [Events and delivery](docs/EVENTI.md) · [Host transaction](examples/host_transaction.exs) |
| Integration notes in Italian | [YAT and Spectre](docs/INTEGRAZIONE.md) · [Portal source map](docs/PORTALE.md) · [Detailed benchmarks](docs/BENCHMARK_20K.md) |
| Source | [Public API](lib/reservo.ex) · [Search](lib/reservo/search.ex) · [PostgreSQL migration](lib/reservo/storage/postgres/migrations/v1.ex) |
