defmodule Flags.LoggerTest do
  # Not async: under async tests, capture_log may catch other tests' messages,
  # and this one asserts that nothing is captured.
  use ExUnit.Case
  import ExUnit.CaptureLog
  require Logger

  test "config :logger applies: config/test.exs's level, as under mix test" do
    assert Logger.level() == :warning
    assert capture_log(fn -> Logger.debug("dropped") end) == ""
    assert capture_log(fn -> Logger.warning("kept") end) =~ "kept"
  end
end
