defmodule Reservo.TestPeer do
  @moduledoc false

  # Control the VM over stdio so tests can also exercise disconnected nodes.
  def start do
    {:ok, peer, _} =
      :peer.start_link(%{
        name: :peer.random_name(~c"reservo"),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"-kernel", ~c"inet_dist_use_interface", ~c"{127,0,0,1}"]
      })

    Process.unlink(peer)
    ExUnit.Callbacks.on_exit(fn -> :peer.stop(peer) end)
    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:reservo])
    peer
  end
end
