defmodule Reservo.Index.Hours do
  @moduledoc false

  alias Reservo.Search.Hours
  @any -1

  def add_zone(table, zone) do
    key = {:clock_zone, zone}
    :ets.update_counter(table, key, {2, 1}, {key, 0})
  end

  def remove_zone(table, zone) do
    key = {:clock_zone, zone}
    if :ets.update_counter(table, key, {2, -1}) == 0, do: :ets.delete(table, key)
  end

  def zones(table), do: :ets.select(table, [{{{:clock_zone, :"$1"}, :_}, [], [:"$1"]}])

  def insert(table, resource, group) do
    rows = postings(resource, group)
    track_clocks(table, rows, 1)
    :ets.insert(table, rows)
  end

  def delete(table, resource, group) do
    rows = postings(resource, group)
    track_clocks(table, rows, -1)
    Enum.each(rows, &:ets.delete_object(table, &1))
  end

  defp track_clocks(_table, [{{:clock, _, @any, @any, _, _}, _, _}], _delta), do: :ok

  defp track_clocks(table, _rows, delta) do
    :ets.update_counter(table, :fixed_clocks, {2, delta}, {:fixed_clocks, 0})
  end

  defp postings(resource, group) do
    for {first, stop, {arrival, departure}} <- Hours.periods(resource.rules) do
      {{:clock, resource.time_zone, arrival, departure, resource.id, first}, stop, group}
    end
  end

  # Resolve instants once per zone. The calendar group in each time posting
  # lets a selective clock lookup skip the much broader day posting list.
  def candidates(table, window, groups) do
    allowed = if groups == :all, do: :all, else: MapSet.new(groups)

    for zone <- zones(table),
        {date, arrival, departure} = Hours.local(window, zone),
        start <- keys(arrival),
        finish <- keys(departure),
        {id, group} <- matching(table, zone, start, finish, Date.to_gregorian_days(date)),
        allowed == :all or MapSet.member?(allowed, group),
        into: MapSet.new(),
        do: id
  end

  defp keys(@any), do: [:_]
  defp keys(time), do: [time, @any]

  defp matching(table, zone, start, finish, day) do
    pattern = {{:clock, zone, start, finish, :"$1", :"$2"}, :"$3", :"$4"}
    guards = [{:"=<", :"$2", day}, {:>, :"$3", day}]
    :ets.select(table, [{pattern, guards, [{{:"$1", :"$4"}}]}])
  end
end
