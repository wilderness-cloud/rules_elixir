defmodule Inventory do
  @moduledoc """
  Stock, priced with Decimal and exported as JSON.
  """

  @typedoc "A SKU, how many are in stock, and the price of one."
  @type item :: {String.t(), non_neg_integer(), Decimal.t()}

  @doc """
  `items` and their total value as JSON. Emits `[:inventory, :exported]`.
  """
  @spec to_json([item()]) :: String.t()
  def to_json(items) do
    total =
      Enum.reduce(items, Decimal.new(0), fn {_sku, quantity, price}, acc ->
        Decimal.add(acc, Decimal.mult(quantity, price))
      end)

    :telemetry.execute([:inventory, :exported], %{count: length(items)}, %{})

    Jason.encode!(%{
      items:
        for {sku, quantity, price} <- items do
          %{sku: sku, quantity: quantity, unit_price: price}
        end,
      total: total
    })
  end
end
