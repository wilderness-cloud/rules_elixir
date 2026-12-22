defmodule Clock do
  @moduledoc """
  Remembers when it started, and in which zone it runs.
  """

  @doc "When the application started."
  def started_at, do: Agent.get(Clock.Server, & &1)

  @doc "From config/runtime.exs (CLOCK_ZONE)."
  def zone, do: Application.fetch_env!(:clock, :zone)
end
