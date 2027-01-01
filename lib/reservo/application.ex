defmodule Reservo.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [
        {Registry,
         keys: :duplicate, name: Reservo.Registry, partitions: System.schedulers_online()},
        {Registry, keys: :unique, name: Reservo.Index.Registry},
        {Registry, keys: :unique, name: Reservo.Cluster.Registry}
      ],
      strategy: :one_for_one,
      name: Reservo.Supervisor
    )
  end
end
