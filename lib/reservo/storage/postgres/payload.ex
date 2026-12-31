defmodule Reservo.Storage.Postgres.Payload do
  @moduledoc false

  # Store only normalized Reservo values. Indexed identifiers, time ranges, and
  # concurrency fields remain independent SQL columns.
  @version :reservo_postgres_v1

  def encode(value), do: :erlang.term_to_binary({@version, value}, [:deterministic])

  def decode(data, module) do
    case unpack(data) do
      {:ok, value} when is_struct(value, module) -> {:ok, value}
      _ -> {:error, :unavailable}
    end
  end

  def decode(data_list, module, fun) do
    data_list
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      {data, transform} = fun.(entry)

      case decode(data, module) do
        {:ok, record} -> {:cont, {:ok, [transform.(record) | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      error -> error
    end
  end

  defp unpack(data) do
    decode_binary(data)
  rescue
    ArgumentError ->
      # On a cold node a normalized domain atom may not yet be interned.
      Enum.each(Application.spec(:reservo, :modules) || [], &Code.ensure_loaded/1)
      Enum.each([Date, DateTime, Time, Calendar.ISO], &Code.ensure_loaded/1)
      decode_loaded(data)
  end

  defp decode_loaded(data) do
    decode_binary(data)
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp decode_binary(data) when is_binary(data) do
    case :erlang.binary_to_term(data, [:safe, :used]) do
      {{@version, value}, used} when used == byte_size(data) -> {:ok, value}
      _ -> {:error, :unavailable}
    end
  end
end
