defmodule Reservo.Search.Hours do
  @moduledoc false

  alias Reservo.{Rules, Window}
  alias Reservo.Window.Request

  # Local microseconds since midnight. Keep midnight distinct from a
  # resource that accepts any requested time.
  @any -1
  @fields [:check_in_time, :check_out_time]

  def filter(%{alternatives?: true}), do: nil
  def filter(%{window: %Request{check_in_time: nil, check_out_time: nil}}), do: nil
  def filter(%{window: window}), do: window

  def value(nil), do: @any
  def value(%Time{} = time), do: Time.diff(time, ~T[00:00:00], :microsecond)

  def local(%Request{} = request, _zone) do
    {request.from, value(request.check_in_time), value(request.check_out_time)}
  end

  def local(%Window{} = window, zone) do
    {:ok, first, last} = Window.in_zone(window, zone)
    {DateTime.to_date(first), value(DateTime.to_time(first)), value(DateTime.to_time(last))}
  end

  def matches?(_resource, nil), do: true

  def matches?(resource, window) do
    {day, arrival, departure} = local(window, resource.time_zone)
    {start, finish} = pair(Rules.on(resource.rules, day))
    compatible?(start, arrival) and compatible?(finish, departure)
  end

  defp compatible?(a, b), do: a == @any or b == @any or a == b

  # Both hours belong to the season of arrival. Split the base schedule
  # only where an override actually changes a clock.
  def periods(rules) do
    base = pair(rules)

    seasons =
      for season <- Map.get(rules, :seasons, []),
          Map.take(season.rules, @fields) != %{},
          hours = pair(Map.merge(rules, season.rules)),
          hours != base,
          do: {season, hours}

    periods(seasons, base, -1)
  end

  defp periods([], base, first), do: [{first, :infinity, base}]

  defp periods([{season, hours} | rest], base, first) do
    start = Date.to_gregorian_days(season.from)
    stop = Date.to_gregorian_days(season.to)
    tail = [{start, stop, hours} | periods(rest, base, stop)]
    if first < start, do: [{first, start, base} | tail], else: tail
  end

  defp pair(rules),
    do: {value(Map.get(rules, :check_in_time)), value(Map.get(rules, :check_out_time))}

  # SQL narrows by all possible hours, including seasonal overrides.
  # The final check always resolves the precise season on the chosen date.
  def columns(resource) do
    {starts, ends} = resource.rules |> periods() |> Enum.map(&elem(&1, 2)) |> Enum.unzip()

    %{
      schedule_zone: resource.time_zone,
      check_in_us: Enum.uniq(starts),
      check_out_us: Enum.uniq(ends)
    }
  end
end
