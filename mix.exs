defmodule Hema.MixProject do
  use Mix.Project

  @source_url "https://github.com/pinatasoftware/hema"

  def project do
    [
      app: :hema,
      version: "0.1.0",
      elixir: "~> 1.19",
      description: "Pure Blood NIF integration for the Erlang/Elixir BEAM.",
      source_url: @source_url,
      homepage_url: @source_url,
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    []
  end
end
