defmodule LoggerConfigTest do
  use ExUnit.Case
  import ExUnit.CaptureLog
  require Logger

  # config/logger.exs sets the level, the default handler and its formatter.
  if System.get_env("APP_STARTED") == "true" do
    test "config :logger applies once the app starts, as under mix test" do
      assert Logger.level() == :warning
      assert capture_log(fn -> Logger.debug("dropped") end) == ""
      assert capture_log(fn -> Logger.warning("kept") end) == "logged warning: kept\n"

      {:ok, handler} = :logger.get_handler_config(:default)
      assert handler.level == :error
      assert handler.formatter == Logger.default_formatter()
    end
  else
    test "Logger stays as the VM booted it without the app, as under mix test --no-start" do
      assert Logger.level() == :debug
    end
  end
end
