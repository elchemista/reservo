defmodule Reservo.Pricing do
  @moduledoc """
  Computes prices from the agreed rate plan with no storage or side effects.

  Daily pricing counts the local dates touched by the sold interval. Nightly
  pricing counts checkout date minus check-in date. Hourly rates round up within
  each uninterrupted rate tier. The quoted total is absent when a selected or
  required line has no price.
  """

  alias Reservo.Pricing.Bitmap
  alias Reservo.{RatePlan, Resource, Window}
  alias Reservo.Window.Bands

  @microseconds_per_hour 3_600_000_000

  @type money :: %{amount: non_neg_integer(), currency: String.t()}
  @type line :: %{
          kind: :base | :extra,
          id: String.t() | nil,
          unit: RatePlan.extra_unit(),
          quantity: non_neg_integer(),
          unit_amount: RatePlan.amount(),
          amount: RatePlan.amount(),
          from: Date.t() | nil
        }
  @type quote :: %{
          rate_plan_id: String.t(),
          rate_plan_version: pos_integer(),
          currency: String.t(),
          total: money() | nil,
          lines: [line()],
          missing: [line()]
        }

  @doc "Assigns stable codes to a validated plan's seasonal rates."
  @spec prepare(RatePlan.t()) :: Bitmap.t()
  def prepare(%RatePlan{} = plan), do: Bitmap.build(plan)

  @doc "Prepares the annual price bitmaps needed by an indexed calendar window."
  @spec prepare(RatePlan.t(), Window.t(), String.t()) ::
          {:ok, Bitmap.t()} | {:error, :invalid_time_zone}
  def prepare(%RatePlan{} = plan, %Window{} = coverage, zone) do
    with {:ok, from, last} <- Window.touched_dates(coverage, zone) do
      {:ok, Bitmap.cache_years(Bitmap.build(plan), from.year, last.year)}
    end
  end

  @doc """
  Quotes one rate plan for a window and party size.

  Pass extra identifiers in `:extras`. All required extras are included
  automatically. A precomputed `:pricing` bitmap can be reused for the same
  resource, rate plan, and version.
  """
  @spec quote(RatePlan.t(), Resource.t(), Window.t(), pos_integer(), keyword()) ::
          {:ok, quote()} | {:error, atom()}
  def quote(plan, resource, window, party_size, opts \\ [])

  def quote(
        %RatePlan{resource_id: id} = plan,
        %Resource{id: id} = resource,
        %Window{} = window,
        party_size,
        opts
      )
      when is_integer(party_size) and party_size > 0 do
    with {:ok, dates} <- dates(window, resource.time_zone),
         {:ok, extras} <- select_extras(plan.extras, Keyword.get(opts, :extras, [])),
         bitmap = rate_bitmap(plan, Keyword.get(opts, :pricing)),
         {:ok, base_lines} <-
           base_lines(bitmap, billing_unit(plan), dates, window, resource.time_zone) do
      lines = base_lines ++ Enum.map(extras, &extra_line(&1, party_size, dates, window))
      missing = Enum.filter(lines, &is_nil(&1.amount))
      total = if missing == [], do: %{amount: sum(lines), currency: plan.currency}

      {:ok,
       %{
         rate_plan_id: plan.id,
         rate_plan_version: plan.version,
         currency: plan.currency,
         total: total,
         lines: lines,
         missing: missing
       }}
    end
  end

  def quote(%RatePlan{resource_id: id}, %Resource{id: id}, _window, _party_size, _opts),
    do: {:error, :invalid_party_size}

  def quote(_plan, _resource, _window, _party_size, _opts), do: {:error, :invalid_rate_plan}

  defp dates(window, zone) do
    with {:ok, from, to} <- Window.in_zone(window, zone),
         {:ok, _, last} <- Window.touched_dates(window, zone) do
      {:ok, %{first: DateTime.to_date(from), last: last, departure: DateTime.to_date(to)}}
    end
  end

  defp select_extras([], []), do: {:ok, []}

  defp select_extras(extras, ids) when is_list(ids) do
    selected = MapSet.new(ids)

    if Enum.all?(selected, fn id -> Enum.any?(extras, &(&1.id == id)) end) do
      {:ok, Enum.filter(extras, &(&1.required or MapSet.member?(selected, &1.id)))}
    else
      {:error, :unknown_extra}
    end
  end

  defp select_extras(_extras, _ids), do: {:error, :invalid_extras}

  defp rate_bitmap(
         %RatePlan{resource_id: resource, id: id, version: version},
         %Bitmap{identity: {resource, id, version}} = bitmap
       ),
       do: bitmap

  defp rate_bitmap(%RatePlan{} = plan, _), do: Bitmap.build(plan)

  defp billing_unit(%RatePlan{unit: :week} = plan),
    do: {:week, Map.get(plan, :weekly_pricing, :period_start)}

  defp billing_unit(plan), do: plan.unit

  defp base_lines(bitmap, {:week, policy}, dates, _window, _zone) do
    nights = billable_nights(dates)

    lines =
      for offset <- 0..(nights - 1)//7 do
        first = Date.add(dates.first, offset)
        amount = week_amount(bitmap, policy, first, min(7, nights - offset))
        line(:base, nil, :week, 1, amount, first)
      end

    {:ok, lines}
  end

  defp base_lines(_bitmap, :night, %{first: first, departure: first}, _window, _zone),
    do: {:error, :invalid_duration}

  defp base_lines(bitmap, :booking, dates, _window, _zone) do
    [{date, 1, {amount, _}}] = Bitmap.runs(bitmap, dates.first, dates.first)
    {:ok, [line(:base, nil, :booking, 1, amount, date)]}
  end

  defp base_lines(bitmap, :hour, dates, window, zone) do
    runs = Bitmap.runs(bitmap, dates.first, dates.last)

    Enum.reduce_while(runs, {:ok, []}, fn {date, days, {amount, _}}, {:ok, acc} ->
      with {:ok, from} <- band_start(date, dates, window, zone),
           {:ok, to} <- band_end(Date.add(date, days - 1), dates, window, zone) do
        duration = DateTime.diff(to, from, :microsecond)
        result = line(:base, nil, :hour, ceil_div(duration, @microseconds_per_hour), amount, date)
        {:cont, {:ok, [result | acc]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, lines} -> {:ok, Enum.reverse(lines)}
      error -> error
    end
  end

  defp base_lines(bitmap, unit, dates, _window, _zone) do
    last = if unit == :night, do: Date.add(dates.departure, -1), else: dates.last
    lines = bitmap |> Bitmap.runs(dates.first, last) |> Enum.flat_map(&band_lines(&1, unit))
    {:ok, lines}
  end

  defp band_start(date, %{first: date}, window, _zone), do: {:ok, window.from}

  defp band_start(date, _dates, window, zone) do
    with {:ok, from} <- Window.day_boundary(date, zone), do: {:ok, Bands.later(from, window.from)}
  end

  defp band_end(date, %{last: date}, window, _zone), do: {:ok, window.to}

  defp band_end(last, _dates, window, zone) do
    with {:ok, to} <- Window.day_boundary(Date.add(last, 1), zone),
         do: {:ok, Bands.earlier(to, window.to)}
  end

  # A non-empty same-day booking still starts one weekly billing period.
  defp billable_nights(dates), do: max(1, Date.diff(dates.departure, dates.first))

  defp week_amount(bitmap, :period_start, first, _nights) do
    [{_, 1, {amount, _}}] = Bitmap.runs(bitmap, first, first)
    amount
  end

  defp week_amount(bitmap, :per_night, first, nights) do
    runs = Bitmap.runs(bitmap, first, Date.add(first, nights - 1))

    # Round once per block in minor units. A missing nightly contribution
    # leaves the entire block unpriced.
    if Enum.all?(runs, fn {_, _, {amount, _}} -> is_integer(amount) end) do
      sum = Enum.sum_by(runs, fn {_, count, {amount, _}} -> count * amount end)
      div(sum + 3, 7)
    end
  end

  defp band_lines({from, days, {amount, weekly}}, unit) when days >= 7 and is_integer(weekly) do
    weeks = div(days, 7)
    week_line = line(:base, nil, :week, weeks, weekly, from)

    case rem(days, 7) do
      0 ->
        [week_line]

      remaining ->
        [week_line, line(:base, nil, unit, remaining, amount, Date.add(from, weeks * 7))]
    end
  end

  defp band_lines({from, days, {amount, _weekly}}, unit),
    do: [line(:base, nil, unit, days, amount, from)]

  defp extra_line(extra, party_size, dates, window) do
    quantity = extra_quantity(extra.unit, party_size, dates, window)
    line(:extra, extra.id, extra.unit, quantity, extra.amount, nil)
  end

  defp extra_quantity(:booking, _, _, _), do: 1
  defp extra_quantity(:person, size, _, _), do: size

  defp extra_quantity(:hour, _, _, window),
    do: ceil_div(DateTime.diff(window.to, window.from, :microsecond), @microseconds_per_hour)

  defp extra_quantity(:day, _, dates, _), do: Date.diff(dates.last, dates.first) + 1
  defp extra_quantity(:night, _, dates, _), do: Date.diff(dates.departure, dates.first)
  defp extra_quantity(:week, _, dates, _), do: ceil_div(billable_nights(dates), 7)

  defp extra_quantity(unit, size, dates, window) do
    period = %{person_day: :day, person_night: :night, person_week: :week}
    size * extra_quantity(Map.fetch!(period, unit), 1, dates, window)
  end

  defp line(kind, id, unit, quantity, rate, from) do
    amount =
      cond do
        quantity == 0 -> 0
        is_integer(rate) -> quantity * rate
        true -> nil
      end

    %{
      kind: kind,
      id: id,
      unit: unit,
      quantity: quantity,
      unit_amount: rate,
      amount: amount,
      from: from
    }
  end

  defp sum(lines), do: Enum.sum_by(lines, & &1.amount)
  defp ceil_div(number, denominator), do: div(number + denominator - 1, denominator)
end
