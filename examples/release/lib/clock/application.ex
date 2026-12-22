defmodule Clock.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      %{
        id: Clock.Server,
        start: {Agent, :start_link, [&DateTime.utc_now/0, [name: Clock.Server]]}
      }
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Clock.Supervisor)
  end
end
