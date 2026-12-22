defmodule HelloTest do
  use ExUnit.Case, async: true

  test "greets in JSON" do
    assert Jason.decode!(Hello.greet("Ada")) == %{
             "greeting" => "Hello, Ada!",
             "from" => "rules_elixir"
           }
  end

  test "the application is started" do
    assert Process.whereis(Hello.Supervisor)
  end
end
