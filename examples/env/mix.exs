defmodule Motd.MixProject do
  use Mix.Project

  def project do
    [
      app: :motd,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: []
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end
end
