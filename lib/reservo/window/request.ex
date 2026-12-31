defmodule Reservo.Window.Request do
  @moduledoc """
  Local dates with optional arrival and departure times, or an exact UTC window.
  The storage envelope is deliberately wider than the eventual sold interval.
  """

  alias Reservo.{Rules, Window}

  @enforce_keys [:from, :to]
  @time_keys [:check_in_time, :check_out_time, "check_in_time", "check_out_time"]
  defstruct [:from, :to, :check_in_time, :check_out_time]

  @type t ::
          %__MODULE__{
            from: Date.t(),
            to: Date.t(),
            check_in_time: Time.t() | nil,
            check_out_time: Time.t() | nil
          }
          | Window.t()

  @doc "Accepts dates with optional local times or two instants with explicit offsets."
  @spec cast(map()) :: {:ok, t()} | {:error, :invalid_window}
  def cast(%{"from" => first, "to" => last} = input),
    do: cast(input |> Map.put(:from, first) |> Map.put(:to, last) |> Map.drop(["from", "to"]))

  def cast(%__MODULE__{} = input) do
    input |> Map.from_struct() |> Map.reject(fn {_, value} -> is_nil(value) end) |> cast()
  end

  def cast(
        %{from: %Date{calendar: Calendar.ISO} = first, to: %Date{calendar: Calendar.ISO} = last} =
          input
      ) do
    with true <- first.year > 0 and last.year < 9999 and not Date.after?(first, last),
         {:ok, times} <- Rules.cast(Map.take(input, @time_keys)) do
      {:ok, struct!(%__MODULE__{from: first, to: last}, times)}
    else
      _ -> {:error, :invalid_window}
    end
  end

  def cast(%{from: <<_::binary-size(10)>> = first, to: <<_::binary-size(10)>> = last} = input) do
    with {:ok, first} <- Date.from_iso8601(first), {:ok, last} <- Date.from_iso8601(last) do
      cast(%{input | from: first, to: last})
    else
      _ -> {:error, :invalid_window}
    end
  end

  def cast(input) when is_map(input) do
    if map_size(Map.take(input, @time_keys)) == 0,
      do: Window.cast(input),
      else: {:error, :invalid_window}
  end

  def cast(_), do: {:error, :invalid_window}

  @doc "Resolves dates at the resource's configured local times. Exact instants stay unchanged."
  @spec resolve(t(), %{
          required(:time_zone) => String.t(),
          required(:rules) => Rules.t(),
          optional(atom()) => term()
        }) ::
          {:ok, Window.t()} | {:error, Window.local_error()}
  def resolve(%Window{} = window, _resource), do: {:ok, window}

  def resolve(%__MODULE__{from: first, to: last} = request, resource) do
    rules = Rules.on(resource.rules, first)

    Window.from_dates(first, last, resource.time_zone,
      check_in: request.check_in_time || Map.get(rules, :check_in_time, ~T[00:00:00]),
      check_out: request.check_out_time || Map.get(rules, :check_out_time, ~T[00:00:00])
    )
  end

  @doc "Bounds all possible local times and offsets before the resource is loaded."
  @spec bounds(t()) :: Window.t()
  def bounds(%Window{} = window), do: window

  def bounds(%__MODULE__{from: first, to: last}) do
    %Window{
      from: DateTime.new!(Date.add(first, -1), ~T[00:00:00], "Etc/UTC"),
      to: DateTime.new!(Date.add(last, 2), ~T[00:00:00], "Etc/UTC")
    }
  end

  @doc false
  @spec shift(t(), String.t(), integer()) :: {:ok, t()} | {:error, Window.local_error()}
  def shift(%Window{} = window, zone, offset), do: Window.shift_days(window, zone, offset)

  def shift(%__MODULE__{} = window, _zone, offset),
    do: {:ok, %{window | from: Date.add(window.from, offset), to: Date.add(window.to, offset)}}

  @doc false
  @spec within?(t(), pos_integer()) :: boolean()
  def within?(%Window{from: first, to: last}, days),
    do: DateTime.diff(last, first, :microsecond) <= days * 86_400_000_000

  def within?(%__MODULE__{from: first, to: last}, days), do: Date.diff(last, first) <= days
end
