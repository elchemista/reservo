defmodule Reservo.Window do
  @moduledoc """
  A half-open interval of instants. Windows include their start and exclude their end.

  Pass ISO 8601 timestamps with an explicit UTC offset to `cast/1`. For civil dates
  and wall times, use `from_local/4` or `from_dates/4` with the resource's time zone.
  """

  @enforce_keys [:from, :to]
  defstruct [:from, :to]

  @type t :: %__MODULE__{from: DateTime.t(), to: DateTime.t()}
  @type input :: t() | %{from: DateTime.t() | String.t(), to: DateTime.t() | String.t()} | map()
  @type local_error ::
          :invalid_window | :invalid_time_zone | :ambiguous_local_time | :nonexistent_local_time

  @doc "Validates an interval and normalizes both endpoints to UTC."
  @spec cast(input()) :: {:ok, t()} | {:error, :invalid_window}
  def cast(%{"from" => from, "to" => to}), do: cast(%{from: from, to: to})

  def cast(%{from: from, to: to}) do
    with {:ok, from} <- instant(from),
         {:ok, to} <- instant(to),
         :lt <- DateTime.compare(from, to) do
      {:ok, %__MODULE__{from: from, to: to}}
    else
      _ -> {:error, :invalid_window}
    end
  end

  def cast(_), do: {:error, :invalid_window}

  @doc """
  Resolves civil times in a named time zone.

  Ambiguous times are rejected by default. Pass `:ambiguous` as `:earliest` or
  `:latest` to choose an occurrence. Nonexistent wall times return an error.
  """
  @spec from_local(NaiveDateTime.t(), NaiveDateTime.t(), String.t(), keyword()) ::
          {:ok, t()} | {:error, local_error()}
  def from_local(from, to, zone, opts \\ [])

  def from_local(%NaiveDateTime{} = from, %NaiveDateTime{} = to, zone, opts)
      when is_binary(zone) do
    resolution = Keyword.get(opts, :ambiguous, :reject)

    with {:ok, from} <- local_instant(from, zone, resolution),
         {:ok, to} <- local_instant(to, zone, resolution) do
      cast(%{from: from, to: to})
    end
  end

  def from_local(_, _, _, _), do: {:error, :invalid_window}

  @doc """
  Builds a window from check-in and check-out dates in a resource's time zone.

  Options `:check_in` and `:check_out` both default to midnight. The departing
  date is excluded when calculating the number of nights.
  """
  @spec from_dates(Date.t(), Date.t(), String.t(), keyword()) ::
          {:ok, t()} | {:error, local_error()}
  def from_dates(from, to, zone, opts \\ [])

  def from_dates(%Date{} = from, %Date{} = to, zone, opts) do
    with %Time{} = check_in <- Keyword.get(opts, :check_in, ~T[00:00:00]),
         %Time{} = check_out <- Keyword.get(opts, :check_out, ~T[00:00:00]) do
      from_local(
        NaiveDateTime.new!(from, check_in),
        NaiveDateTime.new!(to, check_out),
        zone,
        opts
      )
    else
      _ -> {:error, :invalid_window}
    end
  end

  def from_dates(_, _, _, _), do: {:error, :invalid_window}

  @doc "Checks whether the windows intersect. Adjacent windows can be booked independently."
  @spec overlaps?(t(), t()) :: boolean()
  def overlaps?(%__MODULE__{} = first, %__MODULE__{} = second) do
    DateTime.before?(first.from, second.to) and DateTime.before?(second.from, first.to)
  end

  @doc "Checks whether the outer window covers both endpoints of the inner window."
  @spec covers?(t(), t()) :: boolean()
  def covers?(%__MODULE__{} = outer, %__MODULE__{} = inner) do
    not DateTime.after?(outer.from, inner.from) and not DateTime.before?(outer.to, inner.to)
  end

  @doc "Moves both endpoints by civil days while preserving their local wall time."
  @spec shift_days(t(), String.t(), integer()) :: {:ok, t()} | {:error, local_error()}
  def shift_days(%__MODULE__{} = window, _zone, 0), do: {:ok, window}

  def shift_days(%__MODULE__{} = window, zone, days) when is_integer(days) do
    with {:ok, from, to} <- in_zone(window, zone) do
      from_local(shift_local(from, days), shift_local(to, days), zone)
    end
  end

  @doc "Returns both endpoints expressed in the resource's local time zone."
  @spec in_zone(t(), String.t()) ::
          {:ok, DateTime.t(), DateTime.t()} | {:error, :invalid_time_zone}
  def in_zone(%__MODULE__{} = window, zone) do
    with {:ok, from} <- DateTime.shift_zone(window.from, zone, time_zone_database()),
         {:ok, to} <- DateTime.shift_zone(window.to, zone, time_zone_database()) do
      {:ok, from, to}
    else
      _ -> {:error, :invalid_time_zone}
    end
  end

  @doc false
  @spec time_zone_database() :: module()
  def time_zone_database, do: Tz.TimeZoneDatabase

  @doc false
  @spec touched_dates(t(), String.t()) :: {:ok, Date.t(), Date.t()} | {:error, :invalid_time_zone}
  def touched_dates(%__MODULE__{to: to} = window, zone) do
    with {:ok, from, last} <- in_zone(%{window | to: DateTime.add(to, -1, :microsecond)}, zone) do
      {:ok, DateTime.to_date(from), DateTime.to_date(last)}
    end
  end

  @doc false
  @spec day_boundary(Date.t(), String.t()) :: {:ok, DateTime.t()} | {:error, :invalid_time_zone}
  def day_boundary(date, zone) do
    # A midnight DST gap can move the start of the civil day forward.
    case DateTime.new(date, ~T[00:00:00], zone, time_zone_database()) do
      {:ok, datetime} -> instant(datetime)
      {:ambiguous, earliest, _} -> instant(earliest)
      {:gap, _, after_gap} -> instant(after_gap)
      {:error, _} -> {:error, :invalid_time_zone}
    end
  end

  defp instant(%DateTime{calendar: Calendar.ISO} = datetime) do
    datetime |> DateTime.to_unix(:microsecond) |> DateTime.from_unix(:microsecond)
  end

  defp instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> instant(datetime)
      _ -> {:error, :invalid_window}
    end
  end

  defp instant(_), do: {:error, :invalid_window}

  defp local_instant(datetime, zone, resolution) do
    case DateTime.from_naive(datetime, zone, time_zone_database()) do
      {:ok, datetime} -> {:ok, datetime}
      {:ambiguous, earliest, _} when resolution == :earliest -> {:ok, earliest}
      {:ambiguous, _, latest} when resolution == :latest -> {:ok, latest}
      {:ambiguous, _, _} -> {:error, :ambiguous_local_time}
      {:gap, _, _} -> {:error, :nonexistent_local_time}
      {:error, _} -> {:error, :invalid_time_zone}
    end
  end

  defp shift_local(datetime, days) do
    NaiveDateTime.new!(Date.add(DateTime.to_date(datetime), days), DateTime.to_time(datetime))
  end
end
