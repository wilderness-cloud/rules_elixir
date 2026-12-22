defmodule DemoTest do
  use ExUnit.Case, async: true

  test "elixir and erlang code runs" do
    assert Demo.add(1) == 2
    assert :demo_erl.f(1) == 2
    assert Demo.Ignored.hi() == :hi
    # compile_env reads were taken from the config at compile time.
    assert Demo.flag() == :on
  end

  test "config/runtime.exs is loaded, as mix test loads it" do
    assert Application.fetch_env!(:demo, :region) == "local"
  end

  @tag :slow
  test "excluded by --exclude slow" do
    flunk("should have been excluded")
  end
end
