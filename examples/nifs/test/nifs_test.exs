defmodule NifsTest do
  use ExUnit.Case, async: true

  test "argon2_elixir's NIF, from its Makefile" do
    hash = Nifs.hash_password("hunter2")
    assert Nifs.verify_password("hunter2", hash)
    refute Nifs.verify_password("hunter3", hash)
  end

  test "exqlite's NIF, from its Makefile" do
    assert Nifs.sqlite_sum(40, 2) == 42
  end

  test "ex_secp256k1's NIF, precompiled" do
    assert {:ok, <<4, _::binary-size(64)>>} = Nifs.public_key(<<1::256>>)
  end

  test "lazy_html's NIF, precompiled" do
    assert Nifs.text("<p>Hello <b>NIF</b></p>") == "Hello NIF"
  end
end
