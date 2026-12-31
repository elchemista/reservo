defmodule Reservo.Bench.Repo do
  use Ecto.Repo, otp_app: :reservo, adapter: Ecto.Adapters.Postgres
end

defmodule Reservo.Bench.Migration do
  use Ecto.Migration
  alias Reservo.Storage.Postgres.Migrations.V1

  def up do
    V1.up()
  end

  def down do
    V1.down()
  end
end

defmodule Reservo.Bench.Support do
  @moduledoc false

  alias Reservo.Bench.{Migration, Repo}
  alias Reservo.{RatePlan, Resource}
  alias Reservo.Resource.Input
  alias Reservo.Storage.Postgres
  alias Reservo.Storage.Postgres.Payload

  @seed_batch_size 500
  @snapshot_timeout :timer.minutes(5)

  def start_repo(opts \\ []) do
    Logger.configure(level: :warning)
    url = System.fetch_env!("RESERVO_BENCH_DATABASE_URL")
    Repo.start_link(Keyword.merge([url: url, pool_size: 8, log: false], opts))
  end

  def environment do
    %{
      elixir: System.version(),
      otp: System.otp_release(),
      schedulers: System.schedulers_online(),
      postgres: Repo.query!("SHOW server_version").rows
    }
  end

  def with_inventory(count, opts \\ [], run) when is_integer(count) and count > 0 do
    prefix = "reservo_bench_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    engine =
      Reservo.new(
        storage: {Postgres, [repo: Repo, prefix: prefix, snapshot_timeout: @snapshot_timeout]},
        id: prefix,
        index: Keyword.get(opts, :index, true)
      )

    Repo.query!("CREATE SCHEMA " <> prefix)

    try do
      :ok = Ecto.Migrator.up(Repo, 1, Migration, prefix: prefix, log: false)
      seed(prefix, count, Keyword.get(opts, :fixture, &fixture/1))
      Repo.query!("ANALYZE " <> prefix <> ".reservo_resources")
      Repo.query!("ANALYZE " <> prefix <> ".reservo_rate_plans")
      run.(engine, prefix)
    after
      Repo.query!("DROP SCHEMA " <> prefix <> " CASCADE")
    end
  end

  # Seed the new schema in batches so setup stays outside the measurements.
  defp seed(prefix, count, fixture) do
    1..count//1
    |> Stream.chunk_every(@seed_batch_size)
    |> Enum.each(&seed_batch(prefix, &1, fixture))
  end

  defp seed_batch(prefix, numbers, fixture) do
    {resources, plans} =
      numbers
      |> Enum.map(fn n ->
        {resource, plan} = fixture.(n)
        {resource_row(resource), plan_row(plan)}
      end)
      |> Enum.unzip()

    count = length(numbers)

    Repo.transaction(fn ->
      {^count, nil} = Repo.insert_all("reservo_resources", resources, prefix: prefix)
      {^count, nil} = Repo.insert_all("reservo_rate_plans", plans, prefix: prefix)
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> raise "benchmark seed failed (#{inspect(reason)})"
    end
  end

  defp fixture(number) do
    id = Integer.to_string(number)

    {:ok, resource} =
      Resource.cast(id, 2, %Input{
        capacity: rem(number, 8) + 1,
        time_zone: "Etc/UTC",
        attributes: %{"type" => rem(number, 5)}
      })

    {:ok, plan} =
      RatePlan.cast(id, "standard", 1, %{currency: "EUR", unit: :day, amount: 10_000 + number})

    {resource, plan}
  end

  defp resource_row(resource) do
    %{
      id: resource.id,
      revision: resource.revision,
      active: resource.active,
      capacity: resource.capacity,
      preparation_seconds: Map.get(resource.rules, :preparation_seconds, 0),
      turnaround_seconds: Map.get(resource.rules, :turnaround_seconds, 0),
      attributes: resource.attributes,
      payload: Payload.encode(resource)
    }
    |> Map.merge(Reservo.Search.Hours.columns(resource))
  end

  defp plan_row(plan) do
    %{
      resource_id: plan.resource_id,
      id: plan.id,
      version: plan.version,
      attributes: plan.attributes,
      payload: Payload.encode(plan)
    }
  end
end
