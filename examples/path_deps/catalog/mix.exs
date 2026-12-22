defmodule Catalog.MixProject do
  use Mix.Project

  def project do
    [
      app: :catalog,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:jason, "~> 1.4"}]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end
end
