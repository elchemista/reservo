defmodule Reservo.Window.Bands do
  @moduledoc false

  alias Reservo.Window

  @spec day_offset(Date.t()) :: non_neg_integer()
  def day_offset(%Date{year: year} = date), do: Date.diff(date, Date.new!(year, 1, 1))

  @spec year_size(integer()) :: 365 | 366
  def year_size(year), do: if(Calendar.ISO.leap_year?(year), do: 366, else: 365)

  @spec year_bands(Date.t(), Date.t()) :: Enumerable.t()
  def year_bands(%Date{} = from, %Date{} = last) do
    Stream.map(from.year..last.year, fn year ->
      year_from = if from.year == year, do: from, else: Date.new!(year, 1, 1)
      year_last = if last.year == year, do: last, else: Date.new!(year, 12, 31)
      {year, year_from, Date.diff(year_last, year_from) + 1}
    end)
  end

  @spec intersect(Window.t(), Window.t()) :: Window.t() | nil
  def intersect(left, right) do
    if Window.overlaps?(left, right) do
      %Window{from: later(left.from, right.from), to: earlier(left.to, right.to)}
    end
  end

  @spec earlier(DateTime.t(), DateTime.t()) :: DateTime.t()
  def earlier(a, b), do: if(DateTime.before?(a, b), do: a, else: b)

  @spec later(DateTime.t(), DateTime.t()) :: DateTime.t()
  def later(a, b), do: if(DateTime.after?(a, b), do: a, else: b)
end
