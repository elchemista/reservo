defmodule Reservo.Availability.Bitmap do
  @moduledoc """
  Annual occupancy masks derived from authoritative half-open intervals.

  Each local day uses a byte. Zero means free, one means partially occupied and
  two means fully occupied. The exact intervals remain available for partial days
  and for distinguishing bookings that meet at the same endpoint.
  """

  alias Reservo.Window
  alias Reservo.Window.Bands

  @enforce_keys [:coverage, :time_zone, :years, :intervals]
  defstruct [:coverage, :time_zone, :years, :intervals]

  @type t :: %__MODULE__{
          coverage: Window.t(),
          time_zone: String.t(),
          years: %{integer() => binary()},
          intervals: [Window.t()]
        }

  @doc "Merges overlapping and adjacent intervals, then encodes their local-day classifications."
  @spec build([Window.t()], Window.t(), String.t()) :: {:ok, t()} | {:error, :invalid_time_zone}
  def build(windows, coverage, zone) do
    with {:ok, _, _} <- Window.in_zone(coverage, zone) do
      windows =
        windows
        |> Enum.map(&Bands.intersect(&1, coverage))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&DateTime.to_unix(&1.from, :microsecond))
        |> merge_windows()

      with {:ok, days} <- mark_days(windows, zone, %{}) do
        {:ok,
         %__MODULE__{coverage: coverage, time_zone: zone, years: encode(days), intervals: windows}}
      end
    end
  end

  @doc "Checks an interval against the mask and inspects exact intervals on partial days."
  @spec overlaps?(t(), Window.t()) ::
          {:ok, boolean()} | {:error, :outside_coverage | :invalid_time_zone}
  def overlaps?(%__MODULE__{} = bitmap, %Window{} = window) do
    with true <- Window.covers?(bitmap.coverage, window),
         {:ok, first, last} <- Window.touched_dates(window, bitmap.time_zone) do
      classification = masks(Bands.year_bands(first, last), bitmap.years)
      {:ok, occupied?(classification, bitmap.intervals, window)}
    else
      false -> {:error, :outside_coverage}
      {:error, _} = error -> error
    end
  end

  defp occupied?(:occupied, _intervals, _window), do: true
  defp occupied?(:free, _intervals, _window), do: false

  defp occupied?(:partial, intervals, window),
    do: Enum.any?(intervals, &Window.overlaps?(&1, window))

  defp merge_windows(windows) do
    windows
    |> Enum.reduce([], fn
      window, [%Window{} = previous | rest] = acc ->
        if DateTime.after?(window.from, previous.to) do
          [window | acc]
        else
          [%{previous | to: Bands.later(previous.to, window.to)} | rest]
        end

      window, [] ->
        [window]
    end)
    |> Enum.reverse()
  end

  defp mark_days([], _zone, days), do: {:ok, days}

  defp mark_days([window | remaining], zone, days) do
    with {:ok, first, last} <- Window.touched_dates(window, zone),
         {:ok, days} <- mark_range(first, last, window, zone, days) do
      mark_days(remaining, zone, days)
    end
  end

  defp mark_range(first, last, window, zone, days) do
    Enum.reduce_while(Date.range(first, last), {:ok, days}, fn date, {:ok, acc} ->
      case mark_day(date, window, zone, acc) do
        {:ok, _} = result -> {:cont, result}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp mark_day(date, window, zone, days) do
    with {:ok, from} <- Window.day_boundary(date, zone),
         {:ok, to} <- Window.day_boundary(Date.add(date, 1), zone) do
      day = %Window{from: from, to: to}

      case day_status(day, window) do
        0 -> {:ok, days}
        status -> {:ok, put_mark(days, date, status)}
      end
    end
  end

  defp day_status(day, window) do
    cond do
      # Some time-zone changes skipped a civil day altogether.
      not DateTime.before?(day.from, day.to) -> 0
      not Window.overlaps?(day, window) -> 0
      Window.covers?(window, day) -> 2
      true -> 1
    end
  end

  defp put_mark(days, date, status) do
    index = Bands.day_offset(date)
    marks = Map.get(days, date.year, %{})
    Map.put(days, date.year, Map.update(marks, index, status, &max(&1, status)))
  end

  defp encode(days) do
    Map.new(days, fn {year, marks} ->
      # Shared representation with pricing. Index bytes are read in year-local slices.
      bytes =
        for index <- 0..(Bands.year_size(year) - 1), into: <<>>, do: <<Map.get(marks, index, 0)>>

      {year, bytes}
    end)
  end

  defp masks(year_bands, years) do
    Enum.reduce_while(year_bands, :free, fn {year, date, length}, acc ->
      case Map.fetch(years, year) do
        :error ->
          {:cont, acc}

        {:ok, bitmap} ->
          bitmap |> binary_part(Bands.day_offset(date), length) |> classify_mask(acc)
      end
    end)
  end

  defp classify_mask(slice, acc) do
    cond do
      :binary.match(slice, <<2>>) != :nomatch -> {:halt, :occupied}
      :binary.match(slice, <<1>>) != :nomatch -> {:cont, :partial}
      true -> {:cont, acc}
    end
  end
end
