defmodule Hema.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/pinatasoftware/hema"

  def project do
    [
      app: :hema,
      version: @version,
      elixir: "~> 1.19",
      description: "Pure Blood NIF integration for the Erlang/Elixir BEAM.",
      source_url: @source_url,
      homepage_url: @source_url,
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs(),
      package: package()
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
    [
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  # Metadata for `mix hex.publish`; the license text lives in LICENSE.
  defp package do
    [
      name: "hema",
      licenses: ["MITNC-1.1"],
      links: %{
        "GitHub" => @source_url,
        "Blood" => "https://blood-lang.org"
      },
      source_url: @source_url,
      # Never ship locally built libraries: they are per-machine build outputs (see .gitignore).
      exclude_patterns: ["priv/native/*.so", "priv/native/*.dylib", "priv/native/*.dll"]
    ]
  end

  defp docs do
    [
      main: "readme",
      canonical: "https://hexdocs.pm/hema",
      source_ref: "v#{@version}",
      extras: [
        "README.md",
        "docs/architecture.md",
        {"LICENSE", [title: "License"]}
      ],
      assets: %{"docs/assets" => "docs/assets"},
      groups_for_modules: [
        Internals: [Hema.Compiler, Hema.Codegen, Hema.Config, Hema.Effects, Hema.Signature]
      ]
    ]
  end
end
