defmodule Inventory.MixProject do
  use Mix.Project

  def project do
    [
      app: :inventory,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      # Jason compiles its Decimal support only when Decimal (an optional
      # dependency of Jason's) is present, so it must be compiled after it.
      {:jason, "~> 1.4"},
      {:decimal, "~> 3.0"},
      # Built with rebar3, not Mix.
      {:telemetry, "~> 1.3"},
      # Only in MIX_ENV=test, so only in the test's dependency graph.
      {:stream_data, "~> 1.1", only: :test}
    ]
  end
end
