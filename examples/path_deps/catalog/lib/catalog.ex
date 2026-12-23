defmodule Catalog do
  @moduledoc """
  Products, shared by every app that has `{:catalog, path: ...}`.
  """

  @products [
    %{sku: "tea", name: "Green tea", price_pence: 450},
    %{sku: "mug", name: "Mug", price_pence: 900}
  ]

  # From the config of the project being built: catalog's own when it is the
  # one `mix` runs in, the app's when it is a path dependency.
  @currency Application.compile_env!(:catalog, :currency)

  @doc "Every product."
  def products, do: @products

  @doc "The product with `sku`, or nil."
  def find(sku), do: Enum.find(@products, &(&1.sku == sku))

  @doc "The currency prices are shown in."
  def currency, do: @currency

  @doc "The catalog as JSON."
  def to_json, do: Jason.encode!(@products)
end
