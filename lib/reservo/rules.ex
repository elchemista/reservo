defmodule Reservo.Rules do
  @moduledoc """
  Validates booking rules and resolves seasonal overrides by local arrival date.

  Each resource carries its own local schedule and duration limits.
  `available_from` and `available_until` bound the stay by local midnight.
  `maximum_advance_months` bounds checkout relative to the local date today.
  Each seasonal interval is half-open and overrides only its listed rules.
  Preparation and turnaround remain constant for each resource so storage can
  load all relevant allocations before evaluating the requested dates.
  """

  @buffers [:preparation_seconds, :turnaround_seconds]
  @days [:allowed_start_days, :allowed_end_days]
  @times [:check_in_time, :check_out_time]
  @numeric [
    :minimum_notice_seconds,
    :minimum_notice_days,
    :minimum_duration_seconds,
    :maximum_duration_seconds,
    :minimum_nights,
    :maximum_nights
  ]
  @validity [:available_from, :available_until, :maximum_advance_months]
  @keys [:seasons] ++ @validity ++ @buffers ++ @days ++ @times ++ @numeric
  @names Map.new(@keys, &{Atom.to_string(&1), &1})
  @type t :: %{optional(atom()) => non_neg_integer() | [1..7] | Time.t() | Date.t() | [season()]}
  @type season :: %{from: Date.t(), to: Date.t(), rules: t()}

  @doc "Normalizes a single resource's rules and validates its seasonal limits."
  @spec cast(map()) :: {:ok, t()} | {:error, :invalid_rules}
  def cast(rules) do
    with {:ok, fields} <- normalize(rules),
         true <- valid_limits?(fields),
         {:ok, seasons} <- seasons(Map.get(fields, :seasons, []), fields) do
      base = Map.delete(fields, :seasons)
      {:ok, if(seasons == [], do: base, else: Map.put(base, :seasons, seasons))}
    else
      _ -> {:error, :invalid_rules}
    end
  end

  @doc "Returns the rules in effect for the entire booking on its local arrival date."
  @spec on(t(), Date.t()) :: t()
  def on(%{seasons: seasons} = rules, date) do
    case Enum.find(seasons, &(Date.compare(date, &1.from) != :lt and Date.before?(date, &1.to))) do
      nil -> rules
      season -> Map.merge(rules, season.rules)
    end
  end

  def on(rules, _date), do: rules

  defp normalize(rules) when is_map(rules) and not is_struct(rules) do
    Enum.reduce_while(rules, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      key = if is_binary(key), do: Map.get(@names, key), else: key

      with false <- Map.has_key?(acc, key), {:ok, normalized} <- field(key, value) do
        {:cont, {:ok, Map.put(acc, key, normalized)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp normalize(_), do: :error

  defp field(key, value) when key in [:available_from, :available_until], do: date(value)
  defp field(:maximum_advance_months, months) when months in 1..1200, do: {:ok, months}
  defp field(:seasons, values) when is_list(values), do: {:ok, values}

  defp field(key, seconds) when key in @buffers and seconds in 0..2_147_483_647,
    do: {:ok, seconds}

  defp field(key, value) when key in @numeric and is_integer(value) and value >= 0,
    do: {:ok, value}

  defp field(key, days) when key in @days and is_list(days) do
    if Enum.all?(days, &(&1 in 1..7)), do: {:ok, Enum.sort(Enum.uniq(days))}, else: :error
  end

  defp field(key, %Time{calendar: Calendar.ISO} = time) when key in @times, do: {:ok, time}

  defp field(key, <<_::binary-size(5)>> = time) when key in @times,
    do: Time.from_iso8601(time <> ":00")

  defp field(key, time) when key in @times and is_binary(time) do
    if Regex.match?(~r/\A[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?\z/, time),
      do: Time.from_iso8601(time),
      else: :error
  end

  defp field(_, _), do: :error

  defp valid_limits?(rules) do
    valid_dates?(rules) and within?(rules, :minimum_nights, :maximum_nights) and
      within?(rules, :minimum_duration_seconds, :maximum_duration_seconds)
  end

  defp valid_dates?(%{available_from: first, available_until: last}),
    do: Date.before?(first, last)

  defp valid_dates?(_), do: true

  defp within?(rules, lower, upper) do
    not Map.has_key?(rules, upper) or Map.get(rules, lower, 0) <= Map.fetch!(rules, upper)
  end

  defp seasons(entries, base) do
    entries
    |> Enum.reduce_while([], fn entry, acc ->
      case season(entry, base) do
        {:ok, season} -> {:cont, [season | acc]}
        :error -> {:halt, :error}
      end
    end)
    |> sorted_seasons()
  end

  defp sorted_seasons(:error), do: :error

  defp sorted_seasons(entries) do
    sorted = Enum.sort_by(entries, & &1.from, Date)
    if disjoint?(sorted), do: {:ok, sorted}, else: :error
  end

  defp disjoint?([left, right | tail]),
    do: not Date.after?(left.to, right.from) and disjoint?([right | tail])

  defp disjoint?(_), do: true

  defp season(entry, base) when is_map(entry) and map_size(entry) == 3 do
    with {:ok, first} <- date(get(entry, :from)),
         {:ok, last} <- date(get(entry, :to)),
         true <- Date.before?(first, last),
         {:ok, rules} <- normalize(get(entry, :rules)),
         false <- Enum.any?([:seasons] ++ @buffers ++ @validity, &Map.has_key?(rules, &1)),
         true <- valid_limits?(Map.merge(base, rules)) do
      {:ok, %{from: first, to: last, rules: rules}}
    else
      _ -> :error
    end
  end

  defp season(_, _), do: :error
  defp get(entry, key), do: Map.get(entry, key, Map.get(entry, Atom.to_string(key)))
  defp date(%Date{calendar: Calendar.ISO} = date), do: {:ok, date}
  defp date(text) when is_binary(text), do: Date.from_iso8601(text)
  defp date(_), do: :error
end
