defmodule Reservo.Pricing.Bitmap do
  @moduledoc """
  A versioned rate plan encoded as one byte per civil date.

  Codes identify equivalent rates across every year of the plan. Code zero
  denotes a missing rate. A full seven-day run can span December and January.
  """

  alias Reservo.RatePlan
  alias Reservo.Window.Bands

  @enforce_keys [:identity, :default, :seasons, :tiers]
  defstruct [:identity, :default, :seasons, :tiers, years: %{}]

  @type code :: 0..255
  @type t :: %__MODULE__{
          identity: {String.t(), String.t(), pos_integer()},
          default: code(),
          seasons: [{Date.t(), Date.t(), code()}],
          tiers: %{code() => RatePlan.tier()},
          years: %{integer() => binary()}
        }

  @doc "Assigns a shared byte to each distinct rate tier of a validated plan."
  @spec build(RatePlan.t()) :: t()
  def build(%RatePlan{} = plan) do
    base = {plan.amount, plan.weekly_amount}

    codes =
      [base | Enum.map(plan.seasons, &{&1.amount, &1.weekly_amount})]
      |> Enum.uniq()
      |> Enum.reject(&(&1 == {nil, nil}))
      |> Enum.with_index(1)
      |> Map.new()
      |> Map.put({nil, nil}, 0)

    seasons =
      Enum.map(plan.seasons, fn season ->
        {season.from, season.to, Map.fetch!(codes, {season.amount, season.weekly_amount})}
      end)

    %__MODULE__{
      identity: {plan.resource_id, plan.id, plan.version},
      default: Map.fetch!(codes, base),
      seasons: seasons,
      tiers: Map.new(codes, fn {tier, code} -> {code, tier} end)
    }
  end

  @doc "Prepares the annual byte arrays that intersect a calendar range."
  @spec cache_years(t(), integer(), integer()) :: t()
  def cache_years(%__MODULE__{} = bitmap, first, last) when first <= last do
    years = Map.new(first..last, &{&1, encode_year(bitmap, &1)})
    %{bitmap | years: years}
  end

  @doc "Returns consecutive runs of equivalent rates over the inclusive dates."
  @spec runs(t(), Date.t(), Date.t()) :: [{Date.t(), pos_integer(), RatePlan.tier()}]
  def runs(%__MODULE__{seasons: []} = bitmap, first, last) do
    [{first, Date.diff(last, first) + 1, Map.fetch!(bitmap.tiers, bitmap.default)}]
  end

  def runs(%__MODULE__{} = bitmap, first, last) do
    bytes =
      first
      |> Bands.year_bands(last)
      |> Enum.map(fn {year, year_from, length} ->
        binary_part(annual(bitmap, year), Bands.day_offset(year_from), length)
      end)
      |> IO.iodata_to_binary()

    runs(bytes, bitmap.tiers, first, [])
  end

  defp runs(<<>>, _tiers, _date, acc), do: Enum.reverse(acc)

  defp runs(<<code, tail::binary>>, tiers, date, acc) do
    {length, rest} = take_run(tail, code, 1)
    tier = Map.fetch!(tiers, code)
    runs(rest, tiers, Date.add(date, length), [{date, length, tier} | acc])
  end

  # Adapted from the byte run calculation in Yat.Fleet.Prices.Bitmap.
  defp take_run(<<code, rest::binary>>, code, count), do: take_run(rest, code, count + 1)
  defp take_run(rest, _code, count), do: {count, rest}

  defp annual(bitmap, year) do
    case Map.fetch(bitmap.years, year) do
      {:ok, bytes} -> bytes
      :error -> encode_year(bitmap, year)
    end
  end

  defp encode_year(bitmap, year) do
    start = Date.new!(year, 1, 1)
    size = Bands.year_size(year)

    {pieces, filled} =
      Enum.reduce(bitmap.seasons, {[], 0}, fn {from, to, code}, {pieces, filled} ->
        first = max(Date.diff(from, start), 0)
        last = min(Date.diff(to, start), size)

        if first < last do
          segment = [
            :binary.copy(<<bitmap.default>>, first - filled),
            :binary.copy(<<code>>, last - first)
          ]

          {[segment | pieces], last}
        else
          {pieces, filled}
        end
      end)

    IO.iodata_to_binary(Enum.reverse([:binary.copy(<<bitmap.default>>, size - filled) | pieces]))
  end
end
