defmodule Reservo.Availability do
  @moduledoc """
  Evaluates a resource's booking rules against a complete allocation snapshot.

  Time allowances use exact durations in seconds. Night counts, days of notice,
  and allowed start days use the resource's local calendar.
  """

  alias Reservo.{Allocation, Resource, Rules, Window}
  alias Reservo.Availability.Bitmap

  @microseconds_per_second 1_000_000

  @type rules :: Rules.t()
  @type reason ::
          :inactive_resource
          | :capacity_exceeded
          | :invalid_party_size
          | :invalid_time_zone
          | :invalid_clock
          | :insufficient_notice
          | :invalid_start_day
          | :invalid_end_day
          | :invalid_check_in_time
          | :invalid_check_out_time
          | :invalid_duration
          | :outside_availability
          | :too_far_in_advance
          | :availability_unknown
          | :slot_taken

  @doc "Normalizes rule keys and validates durations, day numbers, and minimum/maximum pairs."
  @spec validate_rules(map()) :: {:ok, rules()} | {:error, :invalid_rules}
  defdelegate validate_rules(rules), to: Rules, as: :cast

  @doc "Expands the sold window to include preparation and turnaround."
  @spec bounds(Resource.t(), Window.t()) :: Window.t()
  def bounds(%Resource{rules: rules}, %Window{} = window)
      when not is_map_key(rules, :preparation_seconds) and
             not is_map_key(rules, :turnaround_seconds),
      do: window

  def bounds(%Resource{rules: rules}, %Window{} = window) do
    %Window{
      from: DateTime.add(window.from, -Map.get(rules, :preparation_seconds, 0)),
      to: DateTime.add(window.to, Map.get(rules, :turnaround_seconds, 0))
    }
  end

  @doc "Builds a read-only annual calendar covering the loaded allocation window."
  @spec prepare(Resource.t(), [Allocation.t()], Window.t()) ::
          {:ok, Bitmap.t()} | {:error, :availability_unknown | :invalid_time_zone}
  def prepare(%Resource{time_zone: zone}, allocations, %Window{} = coverage) do
    with {:ok, windows} <- allocation_windows(allocations) do
      Bitmap.build(windows, coverage, zone)
    end
  end

  @doc """
  Checks the sold window and returns the interval to occupy.

  Callers must supply every active allocation that intersects `bounds/2`. For
  index-backed reads, the optional `:calendar` is a projection of that snapshot.
  """
  @spec check(Resource.t(), Window.t(), [Allocation.t()], pos_integer(), DateTime.t(), keyword()) ::
          {:ok, Window.t()} | {:error, reason()}
  def check(resource, window, allocations, party_size, now, opts \\ [])

  def check(%Resource{active: false}, _window, _allocations, _party_size, _now, _opts),
    do: {:error, :inactive_resource}

  def check(%Resource{} = resource, %Window{} = window, allocations, party_size, now, opts) do
    with :ok <- check_party(party_size, resource.capacity),
         :ok <- check_schedule(resource, window, now, Keyword.get(opts, :original_start)),
         occupied = bounds(resource, Keyword.get(opts, :occupancy, window)),
         {:ok, false} <- overlaps_any?(occupied, allocations, Keyword.get(opts, :calendar), now) do
      {:ok, occupied}
    else
      {:ok, true} -> {:error, :slot_taken}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec check_party(term(), pos_integer()) :: :ok | {:error, reason()}
  def check_party(size, _capacity) when not is_integer(size) or size <= 0,
    do: {:error, :invalid_party_size}

  def check_party(size, capacity) when size > capacity, do: {:error, :capacity_exceeded}
  def check_party(_size, _capacity), do: :ok

  @doc false
  @spec check_schedule(map(), Window.t(), DateTime.t(), DateTime.t() | nil) ::
          :ok | {:error, reason()}
  def check_schedule(resource, window, now, original_start \\ nil)

  def check_schedule(%{rules: rules, time_zone: zone}, window, %DateTime{} = now, original_start) do
    with {:ok, local_from, local_to} <- Window.in_zone(window, zone),
         {:ok, local_now} <- DateTime.shift_zone(now, zone, Window.time_zone_database()) do
      from_date = DateTime.to_date(local_from)
      to_date = DateTime.to_date(local_to)
      rules = Rules.on(rules, from_date)
      duration = DateTime.diff(window.to, window.from, :microsecond)

      with :ok <- check_validity(rules, from_date, local_to, local_now),
           :ok <- check_notice(rules, local_from, local_now, original_start),
           :ok <- check_dates(rules, from_date, to_date),
           :ok <- check_time(rules, :check_in_time, local_from, :invalid_check_in_time),
           :ok <- check_time(rules, :check_out_time, local_to, :invalid_check_out_time) do
        check_range(
          rules,
          :minimum_duration_seconds,
          :maximum_duration_seconds,
          duration,
          @microseconds_per_second
        )
      end
    else
      _ -> {:error, :invalid_time_zone}
    end
  end

  def check_schedule(_resource, _window, _now, _original_start), do: {:error, :invalid_clock}

  defp check_validity(rules, first, finish, now) do
    cond do
      Map.has_key?(rules, :available_from) and Date.before?(first, rules.available_from) ->
        {:error, :outside_availability}

      Map.has_key?(rules, :available_until) and exceeds?(finish, rules.available_until) ->
        {:error, :outside_availability}

      Map.has_key?(rules, :maximum_advance_months) and
          exceeds?(finish, Date.shift(DateTime.to_date(now), month: rules.maximum_advance_months)) ->
        {:error, :too_far_in_advance}

      true ->
        :ok
    end
  end

  defp exceeds?(finish, boundary) do
    {:ok, instant} = Window.day_boundary(boundary, finish.time_zone)
    DateTime.after?(finish, instant)
  end

  defp check_notice(rules, first, now, original_start) do
    if original_start && DateTime.compare(first, original_start) == :eq do
      :ok
    else
      seconds = Map.get(rules, :minimum_notice_seconds, 0)
      days = Map.get(rules, :minimum_notice_days, 0)

      if DateTime.diff(first, now, :microsecond) < seconds * @microseconds_per_second or
           Date.diff(DateTime.to_date(first), DateTime.to_date(now)) < days,
         do: {:error, :insufficient_notice},
         else: :ok
    end
  end

  defp check_day(rules, field, date, reason) do
    case Map.get(rules, field, []) do
      [] -> :ok
      days -> if Date.day_of_week(date) in days, do: :ok, else: {:error, reason}
    end
  end

  defp check_time(rules, field, instant, reason) do
    case Map.fetch(rules, field) do
      :error ->
        :ok

      {:ok, expected} ->
        if Time.compare(DateTime.to_time(instant), expected) == :eq,
          do: :ok,
          else: {:error, reason}
    end
  end

  @doc false
  @spec check_dates(rules(), Date.t(), Date.t()) :: :ok | {:error, reason()}
  def check_dates(rules, first, last) do
    with :ok <- check_day(rules, :allowed_start_days, first, :invalid_start_day),
         :ok <- check_day(rules, :allowed_end_days, last, :invalid_end_day) do
      check_range(rules, :minimum_nights, :maximum_nights, Date.diff(last, first), 1)
    end
  end

  defp check_range(rules, lower, upper, amount, unit) do
    cond do
      amount < Map.get(rules, lower, 0) * unit ->
        {:error, :invalid_duration}

      Map.has_key?(rules, upper) and amount > Map.fetch!(rules, upper) * unit ->
        {:error, :invalid_duration}

      true ->
        :ok
    end
  end

  defp overlaps_any?(window, holds, %Bitmap{} = calendar, now) do
    case Bitmap.overlaps?(calendar, window) do
      {:ok, false} -> overlaps_any?(window, holds, nil, now)
      {:ok, true} -> {:ok, true}
      {:error, :outside_coverage} -> {:error, :availability_unknown}
      error -> error
    end
  end

  defp overlaps_any?(_window, [], nil, _now), do: {:ok, false}

  defp overlaps_any?(window, allocations, nil, _now) do
    # Simulation clocks and cursor timestamps must not extend or skip live holds.
    now = DateTime.utc_now()

    with {:ok, windows} <- allocation_windows(Enum.reject(allocations, &expired?(&1, now))) do
      {:ok, Enum.any?(windows, &Window.overlaps?(&1, window))}
    end
  end

  defp expired?(%Allocation{expires_at: %DateTime{} = until}, now),
    do: not DateTime.after?(until, now)

  defp expired?(_, _), do: false

  defp allocation_windows(allocations) when is_list(allocations) do
    Enum.reduce_while(allocations, {:ok, []}, fn
      %Allocation{released_at: nil, window: window}, {:ok, acc} ->
        case Window.cast(window) do
          {:ok, window} -> {:cont, {:ok, [window | acc]}}
          {:error, _} -> {:halt, {:error, :availability_unknown}}
        end

      %Allocation{released_at: %DateTime{}}, {:ok, _} = acc ->
        {:cont, acc}

      _, _ ->
        {:halt, {:error, :availability_unknown}}
    end)
  end

  defp allocation_windows(_), do: {:error, :availability_unknown}
end
