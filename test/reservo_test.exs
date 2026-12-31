defmodule ReservoTest do
  use ExUnit.Case
  doctest Reservo

  test "greets the world" do
    assert Reservo.hello() == :world
  end
end
