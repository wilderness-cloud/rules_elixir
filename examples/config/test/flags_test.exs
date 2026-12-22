defmodule FlagsTest do
  use ExUnit.Case, async: true

  test "compiled against config/test.exs" do
    assert Flags.greeting() == "hello from test"
  end

  test "config/runtime.exs is read when the test starts" do
    # FLAGS_REGION comes from the test target's env (BUILD.bazel).
    assert Flags.region() == "eu-west"
  end
end
