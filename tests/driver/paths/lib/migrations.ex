defmodule Paths.Migrations do
  # Resolved when it compiles, read when it runs: under Bazel, a directory in
  # a sandbox that's gone by then.
  @dir Path.expand("../priv/repo/migrations", __DIR__)

  def dir, do: @dir
end
