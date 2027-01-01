defmodule Reservo.MemoryContractTest do
  use ExUnit.Case, async: true
  alias Reservo.Storage.Memory

  setup do
    store = start_supervised!({Memory, []})
    %{engine: Reservo.new(storage: {Memory, store})}
  end

  use Reservo.Storage.ContractTest, adapter: Memory
end
