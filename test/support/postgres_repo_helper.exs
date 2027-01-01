defmodule Reservo.PostgresTest.Repo do
  use Ecto.Repo, otp_app: :reservo, adapter: Ecto.Adapters.Postgres
end
