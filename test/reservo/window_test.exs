defmodule Reservo.WindowTest do
  use ExUnit.Case, async: true

  alias Reservo.Window

  test "explicit offsets distinguish the two occurrences of the same wall time" do
    attrs = %{"from" => "2025-10-26T02:30:00+02:00", "to" => "2025-10-26T02:30:00+01:00"}
    assert {:ok, window} = Window.cast(attrs)
    assert DateTime.diff(window.to, window.from) == 3600
    assert {:ok, ^window} = Window.shift_days(window, "Europe/Rome", 0)
    assert {:error, :invalid_window} = Window.cast(%{attrs | "to" => "2025-10-26T02:30:00"})
    assert {:error, :invalid_window} = Window.cast(Map.delete(attrs, "to"))
  end

  test "a civil day starts at its first valid instant across skipped and repeated midnights" do
    assert {:ok, gap} = Window.day_boundary(~D[2018-11-04], "America/Sao_Paulo")
    assert DateTime.compare(gap, ~U[2018-11-04 03:00:00Z]) == :eq
    assert {:ok, repeated} = Window.day_boundary(~D[2021-11-07], "America/Havana")
    assert DateTime.compare(repeated, ~U[2021-11-07 04:00:00Z]) == :eq
  end

  test "an unknown zone cannot silently fall back to UTC" do
    zone = "Unknown/Zone"
    assert {:error, :invalid_time_zone} = Window.day_boundary(~D[2032-06-01], zone)
    assert {:error, :invalid_time_zone} = Window.from_dates(~D[2032-06-01], ~D[2032-06-02], zone)
  end
end
