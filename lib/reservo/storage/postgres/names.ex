defmodule Reservo.Storage.Postgres.Names do
  @moduledoc false

  @tables %{
    resources: "reservo_resources",
    rate_plans: "reservo_rate_plans",
    bookings: "reservo_bookings",
    allocations: "reservo_allocations",
    commands: "reservo_commands"
  }

  def table(prefix, kind) do
    quote_identifier(prefix) <> "." <> quote_identifier(Map.fetch!(@tables, kind))
  end

  defp quote_identifier(name) when is_binary(name) and byte_size(name) in 1..63 do
    if not String.valid?(name) or :binary.match(name, <<0>>) != :nomatch do
      raise ArgumentError, "invalid PostgreSQL schema or identifier"
    end

    "\"" <> String.replace(name, "\"", "\"\"") <> "\""
  end

  defp quote_identifier(_), do: raise(ArgumentError, "invalid PostgreSQL schema or identifier")
end
