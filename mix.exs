defmodule Reservo.MixProject do
  use Mix.Project

  def project do
    [
      app: :reservo,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      test_coverage: [summary: [threshold: 90]],
      deps: deps(),
      aliases: [precommit: ["format --check-formatted", "compile --warnings-as-errors", "test"]]
    ]
  end

  def cli, do: [preferred_envs: [precommit: :test]]

  def application do
    [
      mod: {Reservo.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  defp deps do
    [
      {:ecto_sql, "~> 3.13", optional: true},
      {:postgrex, "~> 0.23", optional: true},
      {:jason, "~> 1.4", optional: true},
      {:group, "~> 0.3.2", optional: true},
      {:telemetry, "~> 1.0"},
      {:tz, "~> 0.28"},
      {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4.9", only: [:dev, :test], runtime: false}
    ]
  end
end
