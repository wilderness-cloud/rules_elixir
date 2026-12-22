defmodule Flags do
  @moduledoc """
  One setting fixed at compile time, one read at runtime.
  """

  # Recorded in flags.app, so a release refuses to boot with a different value.
  @greeting Application.compile_env!(:flags, :greeting)

  @doc "Compiled in from config/config.exs and config/<env>.exs."
  def greeting, do: @greeting

  @doc "From config/runtime.exs."
  def region, do: Application.fetch_env!(:flags, :region)
end
