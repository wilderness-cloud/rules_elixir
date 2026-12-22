defmodule Nifs do
  @moduledoc """
  One call into each of four NIF packages, each of whose native half Bazel
  provides in a different shape (see BUILD.bazel).
  """

  @doc "argon2_elixir publishes no precompiled NIF: its Makefile runs."
  def hash_password(password), do: Argon2.hash_pwd_salt(password)

  def verify_password(password, hash), do: Argon2.verify_pass(password, hash)

  @doc "exqlite: built from source here (MODULE.bazel overrides it), from its Makefile."
  def sqlite_sum(a, b) do
    {:ok, conn} = Exqlite.Sqlite3.open(":memory:")
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT ?1 + ?2")
    :ok = Exqlite.Sqlite3.bind(stmt, [a, b])
    {:row, [sum]} = Exqlite.Sqlite3.step(conn, stmt)
    :ok = Exqlite.Sqlite3.close(conn)
    sum
  end

  @doc "ex_secp256k1: rustler_precompiled's artifact for the target platform."
  def public_key(private_key), do: ExSecp256k1.create_public_key(private_key)

  @doc "lazy_html: cc_precompiler's artifact for the target platform."
  def text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text()
end
