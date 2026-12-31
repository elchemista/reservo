defmodule Reservo.Catalog do
  @moduledoc false
  alias Reservo.{Command, RatePlan, Resource}
  alias Reservo.Storage.{Bundle, Slice}

  def register(engine, value, opts) do
    id = Map.get(opts, :id)

    with true <- is_nil(id) or Command.valid_id?(id),
         {:ok, input} <- Resource.cast(id || "", 1, value) do
      args = Map.put(opts, :resource, input)

      Command.run(engine, :register_resource, args, fn _, _, _ ->
        resource = %{input | id: id || Command.id()}

        {:ok, resource, [{:put_resource, resource}], %{resource.id => :absent}, %{},
         :resource_registered}
      end)
    else
      false -> {:error, :invalid_resource}
      error -> error
    end
  end

  def update(engine, id, revision, value, opts) do
    with true <- Command.valid_id?(id) and is_integer(revision) and revision > 0,
         {:ok, validated} <- Resource.cast(id, revision + 1, value) do
      args = Map.merge(opts, %{resource: validated, revision: revision})

      alter_resource(engine, :resource_updated, id, revision, args, fn current ->
        %{validated | active: current.active}
      end)
    else
      false -> {:error, :invalid_resource}
      error -> error
    end
  end

  def set_active(engine, id, revision, active, opts) do
    if Command.valid_id?(id) and is_integer(revision) and revision > 0 do
      args = Map.merge(opts, %{id: id, revision: revision})

      action = if active, do: :resource_activated, else: :resource_deactivated

      alter_resource(engine, action, id, revision, args, fn current ->
        %{current | active: active, revision: current.revision + 1}
      end)
    else
      {:error, :invalid_resource}
    end
  end

  defp alter_resource(engine, action, id, revision, args, update) do
    Command.run(engine, action, args, fn adapter, reader, _ ->
      with {:ok, current} <- adapter.fetch(reader, {:resource, id}),
           :ok <- expect(current.revision, revision) do
        updated = update.(current)
        {:ok, updated, [{:put_resource, updated}], %{id => revision}, %{}, action}
      end
    end)
  end

  def put_rate_plan(engine, id, plan_id, attrs, opts) do
    if Command.valid_id?(id) and Command.valid_id?(plan_id) and is_map(attrs) do
      args = Map.merge(opts, %{resource_id: id, rate_plan_id: plan_id, attrs: attrs})

      Command.run(engine, :put_rate_plan, args, fn adapter, reader, _now ->
        build_rate_plan(adapter, reader, args)
      end)
    else
      {:error, :invalid_rate_plan}
    end
  end

  defp build_rate_plan(
         adapter,
         reader,
         %{resource_id: id, rate_plan_id: plan_id, attrs: attrs} = input
       ) do
    with {:ok, bundle} <-
           bundle(adapter, reader, id, %Slice{selection: [{id, plan_id}], allocations?: false}),
         current <- find_rate(bundle, plan_id),
         version <- if(current, do: current.version, else: 0),
         :ok <- expect(version, Map.get(input, :expected_version, version)),
         {:ok, plan} <- RatePlan.cast(id, plan_id, version + 1, attrs) do
      {:ok, plan, [{:append_rate_plan, plan}], %{id => bundle.resource.revision}, %{},
       :rate_plan_changed}
    end
  end

  def bundle(adapter, reader, id, %Slice{} = slice) do
    case adapter.load(reader, [id], slice) do
      {:ok, [%Bundle{resource: %Resource{id: ^id}} = bundle]} -> {:ok, bundle}
      {:ok, []} -> {:error, :not_found}
      {:ok, _} -> {:error, :unavailable}
      error -> error
    end
  end

  def find_rate(%Bundle{rate_plans: plans}, id) do
    plans |> Enum.filter(&(&1.id == id)) |> Enum.max_by(& &1.version, fn -> nil end)
  end

  defp expect(version, version), do: :ok
  defp expect(_, _), do: {:error, :stale_version}
end
