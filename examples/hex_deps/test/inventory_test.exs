defmodule InventoryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  test "exports the items and their total, Decimals as strings" do
    json =
      Inventory.to_json([{"apple", 3, Decimal.new("0.50")}, {"pear", 2, Decimal.new("1.25")}])

    assert %{"total" => "4.00", "items" => [apple, _pear]} = Jason.decode!(json)
    assert apple == %{"sku" => "apple", "quantity" => 3, "unit_price" => "0.50"}
  end

  test "emits a telemetry event" do
    :telemetry.attach(
      "inventory-test",
      [:inventory, :exported],
      &__MODULE__.handle_event/4,
      self()
    )

    on_exit(fn -> :telemetry.detach("inventory-test") end)

    Inventory.to_json([])
    assert_received {:exported, %{count: 0}}
  end

  property "the total is never negative" do
    check all(
            quantity <- StreamData.non_negative_integer(),
            cents <- StreamData.non_negative_integer()
          ) do
      price = Decimal.div(cents, 100)
      %{"total" => total} = Jason.decode!(Inventory.to_json([{"sku", quantity, price}]))
      assert Decimal.compare(Decimal.new(total), 0) != :lt
    end
  end

  def handle_event(_event, measurements, _metadata, test),
    do: send(test, {:exported, measurements})
end
