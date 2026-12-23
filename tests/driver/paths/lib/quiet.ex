defmodule Paths.Quiet do
  # Every way a compile-time path can reach the beam without being a runtime
  # input. None of them warns.
  require Logger

  # Read at compile time: the attribute holds what was read, not the path.
  @external_resource Path.join(__DIR__, "quiet.ex")
  @lines __DIR__ |> Path.join("quiet.ex") |> File.read!() |> String.split("\n") |> length()
  def lines, do: @lines

  # Logger's macros keep the call's file.
  def hello, do: Logger.info("hello")

  # A location for messages, as Ecto's query expressions keep one.
  def where, do: %{file: __ENV__.file, line: __ENV__.line}

  # As embed_templates defines it: only Mix calls it.
  @root __DIR__
  def __mix_recompile__?, do: not File.dir?(@root)
end
