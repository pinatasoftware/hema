defmodule Bench.MixProject do
  use Mix.Project

  def project do
    [
      app: :bench,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:hema, path: ".."},
      {:rustler, "~> 0.38", runtime: false},
      {:benchee, "~> 1.5", only: :dev}
    ]
  end
end
