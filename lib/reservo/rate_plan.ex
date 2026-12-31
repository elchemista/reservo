defmodule Reservo.RatePlan do
  @moduledoc """
  A versioned list of rates for a resource.

  Amounts use the currency's smallest unit. A missing amount keeps the resource
  available for inquiry. Seasonal entries cover half-open civil date ranges and
  replace the base rates for those dates. Weekly rates can apply to contiguous
  sets of seven days or nights in one price tier.
  """

  alias Reservo.Resource

  @units [:booking, :hour, :day, :night, :week]
  @extra_units @units ++ [:person, :person_day, :person_night, :person_week]
  @weekly_policies [:period_start, :per_night]
  @max_tiers 255

  @enforce_keys [:resource_id, :id, :version, :currency, :unit]
  defstruct [
    :resource_id,
    :id,
    :version,
    :currency,
    :unit,
    :amount,
    :weekly_amount,
    weekly_pricing: :period_start,
    attributes: %{},
    seasons: [],
    extras: []
  ]

  @type amount :: non_neg_integer() | nil
  @type unit :: :booking | :hour | :day | :night | :week
  @type weekly_pricing :: :period_start | :per_night
  @type extra_unit :: unit() | :person | :person_day | :person_night | :person_week
  @type tier :: {amount(), amount()}
  @type season :: %{from: Date.t(), to: Date.t(), amount: amount(), weekly_amount: amount()}
  @type extra :: %{id: String.t(), amount: amount(), unit: extra_unit(), required: boolean()}
  @type t :: %__MODULE__{
          resource_id: String.t(),
          id: String.t(),
          version: pos_integer(),
          currency: String.t(),
          unit: unit(),
          amount: amount(),
          weekly_amount: amount(),
          weekly_pricing: weekly_pricing(),
          attributes: map(),
          seasons: [season()],
          extras: [extra()]
        }

  @doc "Validates an entire rate plan and normalizes its currency, dates, and billing units."
  @spec cast(String.t(), String.t(), pos_integer(), map()) ::
          {:ok, t()} | {:error, :invalid_rate_plan | :too_many_price_tiers}
  def cast(resource_id, id, version, attrs)
      when is_binary(resource_id) and is_binary(id) and is_integer(version) and version > 0 and
             is_map(attrs) do
    with {:ok, currency} <- currency(field(attrs, :currency)),
         {:ok, unit} <- unit(field(attrs, :unit, :booking), @units),
         {:ok, weekly_pricing} <-
           unit(field(attrs, :weekly_pricing, :period_start), @weekly_policies),
         {:ok, tier} <- tier(attrs, unit),
         {:ok, seasons} <- seasons(field(attrs, :seasons, []), unit),
         {:ok, extras} <- extras(field(attrs, :extras, [])),
         :ok <- check_tiers(tier, seasons),
         attributes = field(attrs, :attributes, %{}),
         true <- Resource.valid_attributes?(attributes) do
      {amount, weekly_amount} = tier

      {:ok,
       %__MODULE__{
         resource_id: resource_id,
         id: id,
         version: version,
         currency: currency,
         unit: unit,
         weekly_pricing: weekly_pricing,
         amount: amount,
         weekly_amount: weekly_amount,
         seasons: seasons,
         extras: extras,
         attributes: Map.put(attributes, "offered_extras", Enum.map(extras, & &1.id))
       }}
    else
      {:error, :too_many_price_tiers} = error -> error
      _ -> {:error, :invalid_rate_plan}
    end
  end

  def cast(_resource_id, _id, _version, _attrs), do: {:error, :invalid_rate_plan}

  defp field(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  defp currency(<<a, b, c>> = currency)
       when a in ?A..?Z and b in ?A..?Z and c in ?A..?Z,
       do: {:ok, currency}

  defp currency(_), do: :error

  defp unit(value, allowed) when is_binary(value) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> :error
      matched -> {:ok, matched}
    end
  end

  defp unit(value, allowed), do: if(value in allowed, do: {:ok, value}, else: :error)

  defp tier(attrs, unit) do
    amount = field(attrs, :amount)
    weekly = field(attrs, :weekly_amount)

    if valid_amount?(amount) and valid_amount?(weekly) and
         (is_nil(weekly) or unit in [:day, :night]) do
      {:ok, {amount, weekly}}
    else
      :error
    end
  end

  defp valid_amount?(nil), do: true
  defp valid_amount?(value), do: is_integer(value) and value >= 0

  defp seasons(entries, unit) when is_list(entries) do
    with {:ok, entries} <- normalize_items(entries, &season(&1, unit)),
         sorted = Enum.sort_by(entries, &Date.to_gregorian_days(&1.from)),
         true <- no_overlap?(sorted) do
      {:ok, sorted}
    else
      _ -> :error
    end
  end

  defp seasons(_, _), do: :error

  defp season(attrs, unit) when is_map(attrs) do
    with {:ok, from} <- date(field(attrs, :from)),
         {:ok, to} <- date(field(attrs, :to)),
         :lt <- Date.compare(from, to),
         {:ok, {amount, weekly_amount}} <- tier(attrs, unit) do
      {:ok, %{from: from, to: to, amount: amount, weekly_amount: weekly_amount}}
    else
      _ -> :error
    end
  end

  defp season(_, _), do: :error

  defp no_overlap?([left, right | tail]) do
    Date.compare(left.to, right.from) != :gt and no_overlap?([right | tail])
  end

  defp no_overlap?(_), do: true

  defp date(%Date{calendar: Calendar.ISO} = value), do: {:ok, value}
  defp date(value) when is_binary(value), do: Date.from_iso8601(value)
  defp date(_), do: :error

  defp extras(entries) when is_list(entries) do
    with {:ok, entries} <- normalize_items(entries, &extra/1),
         ids = Enum.map(entries, & &1.id),
         true <- length(ids) == MapSet.size(MapSet.new(ids)) do
      {:ok, entries}
    else
      _ -> :error
    end
  end

  defp extras(_), do: :error

  @doc false
  @spec valid_extra_id?(term()) :: boolean()
  def valid_extra_id?(id), do: Resource.valid_text?(id) and id != ""

  defp extra(attrs) when is_map(attrs) do
    id = field(attrs, :id)

    with true <- valid_extra_id?(id),
         {:ok, unit} <- unit(field(attrs, :unit, :booking), @extra_units),
         amount <- field(attrs, :amount),
         true <- valid_amount?(amount),
         required when is_boolean(required) <- field(attrs, :required, false) do
      {:ok, %{id: id, amount: amount, unit: unit, required: required}}
    else
      _ -> :error
    end
  end

  defp extra(_), do: :error

  defp check_tiers(base, seasons) do
    tiers =
      [base | Enum.map(seasons, &{&1.amount, &1.weekly_amount})]
      |> Enum.reject(&(&1 == {nil, nil}))
      |> MapSet.new()

    if MapSet.size(tiers) <= @max_tiers, do: :ok, else: {:error, :too_many_price_tiers}
  end

  defp normalize_items(items, cast) do
    result =
      Enum.reduce_while(items, [], fn value, acc ->
        case cast.(value) do
          {:ok, normalized} -> {:cont, [normalized | acc]}
          :error -> {:halt, :error}
        end
      end)

    case result do
      :error -> :error
      list -> {:ok, Enum.reverse(list)}
    end
  end
end
