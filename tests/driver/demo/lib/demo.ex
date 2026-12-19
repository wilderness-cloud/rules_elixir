defmodule Demo do
  @flag Application.compile_env(:demo, :flag, :default)
  @missing Application.compile_env(:demo, [:nested, :key], :fallback)

  def flag, do: @flag
  def missing, do: @missing

  def add(x) do
    y = x + 1
    y
  end

  def unused(x), do: x * 2
end

defmodule Demo.Ignored do
  def hi, do: :hi
end
