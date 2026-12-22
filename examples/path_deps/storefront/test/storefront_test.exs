defmodule StorefrontTest do
  use ExUnit.Case, async: true

  test "prices a basket from the catalog" do
    assert Storefront.total(["tea", "mug", "tea", "nope"]) == 1800
  end

  test "the catalog's own Hex dep came from this app's lock" do
    assert [%{"sku" => "tea"} | _] = Jason.decode!(Catalog.to_json())
    assert Application.spec(:catalog, :applications) |> Enum.member?(:jason)
  end
end
