defmodule Storefront do
  @moduledoc """
  Prices a basket from the shared catalog.
  """

  @doc "The total, in pence, of `skus` (unknown ones are skipped)."
  def total(skus) do
    skus
    |> Enum.map(&Catalog.find/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(& &1.price_pence)
    |> Enum.sum()
  end

  @doc "The basket as JSON."
  def basket_json(skus) do
    Jason.encode!(%{skus: skus, total: total(skus), currency: Catalog.currency()})
  end
end
