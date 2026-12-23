defmodule CatalogTest do
  use ExUnit.Case, async: true

  test "finds a product by sku" do
    assert %{name: "Mug"} = Catalog.find("mug")
    assert Catalog.find("nope") == nil
  end

  # Tested on its own, catalog is the root project. storefront_test.exs
  # checks the other side: inside storefront, storefront's apply.
  test "compiled against its own config" do
    assert Catalog.currency() == "GBP"
  end

  test "its Hex deps come from its own lock" do
    assert Application.spec(:jason, :vsn) == ~c"1.4.4"
    assert [%{"sku" => "tea"} | _] = Jason.decode!(Catalog.to_json())
  end
end
