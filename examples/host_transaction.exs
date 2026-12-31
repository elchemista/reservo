defmodule Reservo.Examples.HostTransaction do
  @moduledoc """
  Composes authorization, Reservo and a durable notification job in an Ecto transaction.

  The host supplies its own authorization and job functions. Call both in the
  transaction that owns the resource rights and the notification records.
  """

  @spec confirm(
          module(),
          Reservo.Engine.t(),
          map(),
          (-> :ok | {:error, term()}),
          (Reservo.Event.t() -> :ok | {:error, term()})
        ) ::
          {:ok, Reservo.Storage.Receipt.t()} | {:error, term()}
  def confirm(repo, engine, attrs, authorize, enqueue) do
    repo.transact(fn ->
      with {:ok, _} <- repo.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ"),
           :ok <- authorize.(),
           {:ok, receipt} <- Reservo.confirm(engine, attrs),
           :ok <- enqueue_once(receipt, enqueue) do
        {:ok, receipt}
      end
    end)
  end

  defp enqueue_once(%{replayed?: true}, _enqueue), do: :ok

  defp enqueue_once(receipt, enqueue) do
    Enum.reduce_while(receipt.events, :ok, fn event, :ok ->
      case enqueue.(event) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
