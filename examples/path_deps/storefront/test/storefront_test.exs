defmodule StorefrontTest do
  use ExUnit.Case, async: true

  test "prices a basket from the catalog" do
    assert Storefront.total(["tea", "mug", "tea", "nope"]) == 1800
    assert %{"total" => 450, "currency" => "EUR"} = Jason.decode!(Storefront.basket_json(["tea"]))
  end

  # catalog_test.exs checks the other side: on its own, catalog gets "GBP"
  # and jason 1.4.4.
  test "catalog is compiled against this app's config, not its own" do
    assert Catalog.currency() == "EUR"
  end

  test "catalog's Hex deps come from this app's lock" do
    assert Application.spec(:jason, :vsn) == ~c"1.4.5"
    assert [%{"sku" => "tea"} | _] = Jason.decode!(Catalog.to_json())

    # storefront's jason and catalog's are one application, not two of one name.
    jasons = for dir <- :code.get_path(), File.exists?(Path.join(dir, "jason.app")), do: dir

    assert length(jasons) == 1,
           "jason on the code path #{length(jasons)} times: #{inspect(jasons)}"
  end
end
