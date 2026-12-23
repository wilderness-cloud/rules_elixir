defmodule MotdTest do
  use ExUnit.Case, async: true

  # The variables come from the test target's env (BUILD.bazel). By now the
  # driver has changed into this project's directory, as `mix test` runs in
  # the project root.

  test "the suite runs in the project directory, where a runfiles-relative path breaks" do
    assert File.regular?("motd.txt")
    # motd.txt's rootpath, which a native test would get.
    refute File.exists?("env/motd.txt")
  end

  test "$(rootpath) of a file in this repository is absolute" do
    assert Path.type(System.fetch_env!("MOTD")) == :absolute
    assert Motd.message() == "Hello from motd.txt"
  end

  test "$(rlocationpath) names the same file" do
    assert System.fetch_env!("MOTD_RLOCATION") == System.fetch_env!("MOTD")
  end

  test "a binary from another repository runs" do
    tool = System.fetch_env!("TOOL")
    assert Path.type(tool) == :absolute
    refute tool =~ "/../"
    assert System.fetch_env!("TOOL_RLOCATION") == tool
    assert {version, 0} = System.cmd(tool, ["--version"])
    assert version =~ "GNU Make"
  end

  test "the rest of a value is shell-expanded" do
    assert System.fetch_env!("SCRATCH") == Path.join(System.fetch_env!("TEST_TMPDIR"), "scratch")
  end
end
