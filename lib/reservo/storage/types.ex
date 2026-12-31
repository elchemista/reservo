defmodule Reservo.Storage.Selector do
  @moduledoc "Filters supported by a candidate scan."
  defstruct mode: :search, selection: :all, capacity: 1, filters: %{}, hours: nil
  @type selection :: :all | [{Reservo.Storage.id(), Reservo.Storage.id()}]
  @type t :: %__MODULE__{
          mode: :inventory | :search,
          selection: selection(),
          capacity: pos_integer(),
          filters: map(),
          hours: Reservo.Window.Request.t() | nil
        }
end

defmodule Reservo.Storage.Page do
  @moduledoc "Batch size and opaque cursor for a single snapshot."
  defstruct limit: 100, cursor: nil
  @type t :: %__MODULE__{limit: pos_integer(), cursor: term()}
end

defmodule Reservo.Storage.Batch do
  @moduledoc "Candidate resource IDs and their committed revisions."
  defstruct entries: [], cursor: nil
  @type t :: %__MODULE__{entries: [{Reservo.Storage.id(), pos_integer()}], cursor: term()}
end

defmodule Reservo.Storage.Slice do
  @moduledoc """
  Requested window and rate plans. Include preparation and turnaround when
  loading allocations. For tariff-only reads, `allocations?: false` allows
  adapters to skip loading the calendar. A selection of `[]` needs no plans.
  """
  defstruct window: nil, selection: :all, allocations?: true

  @type t :: %__MODULE__{
          window: Reservo.Window.t() | nil,
          allocations?: boolean(),
          selection: Reservo.Storage.Selector.selection()
        }
end

defmodule Reservo.Storage.Bundle do
  @moduledoc "The inputs for evaluating one resource. An empty allocation list denotes a free calendar."
  @enforce_keys [:resource]
  defstruct [:resource, rate_plans: [], allocations: []]

  @type t :: %__MODULE__{
          resource: Reservo.Resource.t(),
          rate_plans: [Reservo.RatePlan.t()],
          allocations: [Reservo.Allocation.t()]
        }
end

defmodule Reservo.Storage.ChangeSet do
  @moduledoc "A complete command and the revisions required to apply it atomically."
  @enforce_keys [:caller_id, :command_id, :fingerprint, :expected, :operations, :receipt]
  defstruct @enforce_keys

  @type operation ::
          {:put_resource, Reservo.Resource.t()}
          | {:append_rate_plan, Reservo.RatePlan.t()}
          | {:put_booking, Reservo.Booking.t()}
          | {:release, Reservo.Allocation.t()}
          | {:allocate, Reservo.Allocation.t()}
  @type t :: %__MODULE__{
          caller_id: Reservo.Storage.id(),
          command_id: Reservo.Storage.id(),
          fingerprint: binary(),
          expected: %{required(Reservo.Storage.id()) => :absent | pos_integer()},
          operations: [operation()],
          receipt: Reservo.Storage.Receipt.t()
        }
end

defmodule Reservo.Storage.Receipt do
  @moduledoc "Original result of a command, including its revisions and committed events."
  @enforce_keys [:caller_id, :command_id, :fingerprint, :result, :revisions, :events]
  defstruct @enforce_keys ++ [replayed?: false]

  @type t :: %__MODULE__{
          caller_id: Reservo.Storage.id(),
          command_id: Reservo.Storage.id(),
          fingerprint: binary(),
          result:
            Reservo.Resource.t()
            | Reservo.Booking.t()
            | Reservo.Allocation.t()
            | Reservo.RatePlan.t(),
          revisions: %{required(Reservo.Storage.id()) => pos_integer()},
          events: [Reservo.Event.t()],
          replayed?: boolean()
        }
end
