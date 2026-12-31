defmodule Reservo.Search.Reader do
  @moduledoc false

  alias Reservo.Storage.{Batch, Bundle, Page}

  @batch_size 512

  @doc "Reduces ordered batches within a single adapter snapshot."
  def scan(adapter, reader, selector, acc, reduce) do
    scan(adapter, reader, selector, %Page{limit: @batch_size}, acc, reduce)
  end

  @doc "Loads exactly the resources requested in the order of the scan rows."
  def load(adapter, reader, rows, slice) do
    ids = Enum.map(rows, &elem(&1, 0))

    with {:ok, bundles} <- adapter.load(reader, ids, slice) do
      correlate(rows, bundles)
    end
  end

  defp correlate(rows, bundles) do
    by_id = Map.new(bundles, fn %Bundle{resource: resource} = bundle -> {resource.id, bundle} end)

    if length(rows) == map_size(by_id) and length(rows) == length(bundles) do
      correlate_rows(rows, by_id, [])
    else
      {:error, :unavailable}
    end
  end

  defp correlate_rows([{id, revision} | rows], by_id, acc) do
    case Map.fetch(by_id, id) do
      {:ok, %Bundle{resource: %{revision: ^revision}} = bundle} ->
        correlate_rows(rows, by_id, [bundle | acc])

      _ ->
        {:error, :unavailable}
    end
  end

  defp correlate_rows([], _by_id, acc), do: {:ok, Enum.reverse(acc)}

  defp scan(adapter, reader, selector, page, acc, reduce) do
    with {:ok, %Batch{entries: entries, cursor: cursor}} <- adapter.scan(reader, selector, page),
         :ok <- validate_batch(entries, cursor, page),
         {:cont, acc} <- reduce.(entries, acc) do
      case cursor do
        nil -> {:ok, acc}
        cursor -> scan(adapter, reader, selector, %{page | cursor: cursor}, acc, reduce)
      end
    else
      {:halt, acc} -> {:ok, acc}
      {:error, _} = error -> error
    end
  end

  defp validate_batch([], nil, _page), do: :ok

  defp validate_batch(entries, cursor, page) when is_list(entries) and entries != [] do
    if length(entries) <= page.limit and (cursor == nil or cursor != page.cursor) do
      :ok
    else
      {:error, :unavailable}
    end
  end

  defp validate_batch(_entries, _cursor, _page), do: {:error, :unavailable}
end
