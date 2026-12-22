defmodule Hello do
  @moduledoc "Says hello, in JSON."

  @doc "A JSON greeting for `name`."
  def greet(name) do
    Jason.encode!(%{greeting: "Hello, #{name}!", from: Application.fetch_env!(:hello, :from)})
  end
end
