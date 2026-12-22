defmodule Nifs.MixProject do
  use Mix.Project

  def project do
    [app: :nifs, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:argon2_elixir, "~> 4.1"},
      {:exqlite, "~> 0.40"},
      {:ex_secp256k1, "~> 0.8"},
      {:lazy_html, "~> 0.1"}
    ]
  end
end
