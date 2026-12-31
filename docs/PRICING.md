# Dates, availability and pricing

[README](../README.md) · [Storage contract](STORAGE.md) · [Portal references](PORTALE.md#prenotazioni-calendario-e-prezzi)

## Booking windows

Search, availability, estimates, confirmations and reschedules accept
`window: %{from: ~D[2027-08-07], to: ~D[2027-08-14]}` or two ISO date
strings. Each resource resolves those dates in its own time zone using
its arrival rules. Add `check_in_time` or `check_out_time` to the date
map to request either local time explicitly. A fixed hour must match.
A time absent from both the request and the rules defaults to local midnight. A
same-date request needs a later checkout time. An ambiguous or missing
local time excludes the option and returns an error on a direct booking.

For exact intervals pass `DateTime` values or timestamps with an explicit offset.
The engine checks the supplied instants against the configured local times.
Reservo treats each interval as half-open, so a booking ending at 14:00
leaves 14:00 available unless a turnaround gap applies.

```elixir
{:ok, window} =
  Reservo.Window.cast(%{
    from: "2027-07-18T10:00:00+02:00",
    to: "2027-07-18T14:00:00+02:00"
  })
```

Use the resource's time zone for civil dates. The example below covers seven
nights even when a daylight saving transition changes the elapsed hours.

```elixir
{:ok, stay} =
  Reservo.Window.from_dates(
    ~D[2027-10-28],
    ~D[2027-11-04],
    "Europe/Rome",
    check_in: ~T[15:00:00],
    check_out: ~T[10:00:00]
  )
```

`Window.from_local/4` also accepts two `NaiveDateTime` values. If a local time
occurs twice, use `ambiguous: :earliest` or `ambiguous: :latest` to choose an
occurrence. A nonexistent local time returns `{:error, :nonexistent_local_time}`.

## Resource rules

Supply rules in `Reservo.Resource.rules/1` or `%Reservo.Resource.Input{rules: rules}`.
See [resource configuration](RULES.md) for seasonal examples. Searching,
estimating and confirming share the same checks. When extending an ongoing
booking on the same resource with the original start, notice is waived.
Capacity, duration, times, conflicts and price are checked again.

| Rule | Meaning |
|---|---|
| `available_from` | Earliest start, inclusive local date |
| `available_until` | Exclusive local date boundary. Checkout at the boundary itself is permitted |
| `maximum_advance_months` | Latest checkout is the start of the local date obtained by shifting today forward by this many calendar months |
| `minimum_notice_seconds` | Minimum elapsed time before the booking starts |
| `minimum_notice_days` | Minimum difference in local calendar dates before the booking starts |
| `minimum_duration_seconds`, `maximum_duration_seconds` | Minimum and maximum elapsed booking duration |
| `minimum_nights`, `maximum_nights` | Minimum and maximum number of local nights |
| `allowed_start_days`, `allowed_end_days` | Allowed ISO weekdays, Monday 1 through Sunday 7. An empty list allows every day |
| `check_in_time`, `check_out_time` | Required local wall times as `Time`, HH:MM or HH:MM:SS |
| `seasons` | Disjoint intervals of local arrival dates with rule overrides |
| `preparation_seconds`, `turnaround_seconds` | Occupy additional time before and after the sold interval |

Omitted minimums and buffers default to zero. Omitted maximums leave the
duration unbounded. Adding a turnaround to one booking can affect the
availability of the next booking without changing either quoted price.

## Seasonal rates and extras

Each rate plan has a currency and an amount in minor units. A seasonal range
has an inclusive starting date and an exclusive ending date. Keep seasonal
ranges disjoint. The base rate applies on dates outside the ranges. A season
sets its own amount and optional weekly amount.

```elixir
{:ok, receipt} =
  Reservo.put_rate_plan(engine, "boat-1", "charter", %{
    currency: "EUR",
    unit: :night,
    amount: 50_000,
    weekly_amount: 300_000,
    seasons: [
      %{from: ~D[2027-07-01], to: ~D[2027-09-01], amount: 72_000, weekly_amount: 450_000}
    ],
    extras: [
      %{id: "linen", amount: 2_000, unit: :person, required: true},
      %{id: "equipment", amount: 10_000, unit: :booking}
    ]
  })
```

| Base unit | What it charges |
|---|---|
| `:booking` | Once at the rate in effect on the local starting date |
| `:hour` | Elapsed hours rounded up within each contiguous rate tier |
| `:day` | The local dates the window touches |
| `:night` | The difference between the local checkout and check-in dates |
| `:week` | One period for every seven local nights, with the selected weekly pricing policy |

With `:week`, `weekly_pricing: :period_start` charges the full rate on the
first date of each started seven-night block. A rate change mid-block
creates no second charge. `:per_night` sums each night's weekly rate and
divides by seven, rounding once per block to the nearest minor unit. This
also prorates a partial final block. A missing required rate leaves the
quote incomplete. A same-day rental starts at least one billing night for
weekly calculations. Arrival on Saturday at 15:00 and departure on the next
Saturday at 10:00 is one week. Under `:day` it touches eight dates.

For `:day` and `:night`, `weekly_amount` replaces the daily or nightly charge
for every seven consecutive units at the same rate. The daily or nightly amount
applies to the remaining units. Equivalent rates remain contiguous across the
end of the year.

Extra units also include `:person`, `:person_day`, `:person_night` and
`:person_week`. Weekly extras charge each started seven-night period in
full, even on a prorated base plan. Every
required extra is included. Pass optional extra IDs as `extras: ["equipment"]`
in the search, estimate or confirmation input to include them in the quoted
total.

A missing amount returns a quote with `total: nil` and the unpriced lines in
`missing`. Search results list these options in `quote_required`. Confirmation
requires a complete stored rate or an authorized `agreed_total` supplied by
the application. Estimate and confirmation both use the same pricing logic.
