defmodule GreeterTest do
  use ExUnit.Case, async: true

  # The examples in @doc run as tests: docs are compiled into the beams.
  doctest Greeter

  test "rejects a non-string name" do
    assert_raise FunctionClauseError, fn -> Greeter.hello(:ada) end
  end
end
