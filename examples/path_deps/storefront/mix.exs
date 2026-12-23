defmodule Storefront.MixProject do
  use Mix.Project

  def project do
    [
      app: :storefront,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [
        {:catalog, path: "../catalog"},
        {:jason, "~> 1.4"}
      ]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end
end
