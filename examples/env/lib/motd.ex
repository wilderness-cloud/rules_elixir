defmodule Motd do
  @moduledoc """
  The message of the day, from the file `$MOTD` names.
  """

  @doc "The message in the file the MOTD environment variable names."
  @spec message() :: String.t()
  def message, do: "MOTD" |> System.fetch_env!() |> File.read!() |> String.trim()
end
