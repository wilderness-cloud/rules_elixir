defmodule Greeter do
  @moduledoc """
  Greets people.
  """

  @doc """
  A greeting for `name`.

      iex> Greeter.hello("Ada")
      "Hello, Ada!"

  """
  @spec hello(String.t()) :: String.t()
  def hello(name) when is_binary(name), do: "Hello, #{name}!"

  @doc """
  Greets each of `names`, in order.

      iex> Greeter.hello_all(["Ada", "Grace"])
      ["Hello, Ada!", "Hello, Grace!"]

  """
  @spec hello_all([String.t()]) :: [String.t()]
  def hello_all(names), do: Enum.map(names, &hello/1)
end
