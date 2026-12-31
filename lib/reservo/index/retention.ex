defmodule Reservo.Index.Retention do
  @moduledoc false

  alias Reservo.Window
  alias Reservo.Window.Request

  @default_days 400

  def new!(opts) do
    history = Keyword.get(opts, :history_days, 0)
    zone = Keyword.get(opts, :time_zone, "Etc/UTC")

    unless is_integer(history) and history >= 0 and is_binary(zone) and
             match?({:ok, _}, Window.day_boundary(Date.utc_today(), zone)),
           do: raise(ArgumentError, "expected non-negative history_days and an IANA time_zone")

    %{history_days: history, time_zone: zone, horizon: horizon!(opts)}
  end

  defp horizon!(opts) do
    case {Keyword.fetch(opts, :horizon_days), Keyword.fetch(opts, :horizon_months)} do
      {:error, :error} -> [day: @default_days]
      {{:ok, days}, :error} when is_integer(days) and days > 0 -> [day: days]
      {:error, {:ok, months}} when is_integer(months) and months > 0 -> [month: months]
      _ -> raise ArgumentError, "specify one positive horizon_days or horizon_months"
    end
  end

  def coverage(policy, now) do
    today = local_today(policy, now)
    {:ok, first} = Window.day_boundary(Date.add(today, -policy.history_days), policy.time_zone)
    {:ok, stop} = Window.day_boundary(Date.shift(today, policy.horizon), policy.time_zone)
    %Window{from: first, to: stop}
  end

  # A refresh can start before midnight and publish after it. In that case
  # schedule the next generation immediately, even for long refresh intervals.
  def rollover_ms(policy, now, current) do
    if coverage(policy, now) == current do
      tomorrow = Date.add(local_today(policy, now), 1)
      {:ok, boundary} = Window.day_boundary(tomorrow, policy.time_zone)
      max(1, DateTime.diff(boundary, now, :millisecond) + 1)
    else
      0
    end
  end

  defp local_today(policy, now) do
    now
    |> DateTime.shift_zone!(policy.time_zone, Window.time_zone_database())
    |> DateTime.to_date()
  end

  # Request.bounds/1 includes a safety margin for every possible time zone.
  # At the cache boundary, check actual inventory zones before falling back.
  def covers_dates?(coverage, %Request{from: first, to: last}, zone) do
    {:ok, lower} = Window.day_boundary(first, zone)
    {:ok, upper} = Window.day_boundary(Date.add(last, 1), zone)
    Window.covers?(coverage, %Window{from: lower, to: upper})
  end

  def project(bundle, coverage, opts) do
    resource = bundle.resource
    {:ok, first, last} = Window.touched_dates(coverage, resource.time_zone)

    if (opts.active_only and not resource.active) or outside?(resource.rules, first, last) do
      {:omitted, resource.id, resource.revision, resource.time_zone}
    else
      rules = trim(resource.rules, first, last)
      plans = Enum.map(bundle.rate_plans, &trim(&1, first, last))
      %{bundle | resource: %{resource | rules: rules}, rate_plans: plans}
    end
  end

  defp trim(%{seasons: seasons} = value, first, last) when seasons != [] do
    %{
      value
      | seasons:
          Enum.filter(seasons, &(Date.after?(&1.to, first) and not Date.after?(&1.from, last)))
    }
  end

  defp trim(value, _, _), do: value

  defp outside?(rules, first, last) do
    (Map.has_key?(rules, :available_from) and Date.after?(rules.available_from, last)) or
      (Map.has_key?(rules, :available_until) and not Date.after?(rules.available_until, first))
  end
end
