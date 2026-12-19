defmodule RulesElixir.CompileEnv do
  @moduledoc """
  Records `Application.compile_env/3` reads during compilation — what Mix
  stores under `compile_env` in the `.app` file.

  The Elixir compiler emits a `{:compile_env, app, path, return}` tracer event
  for every read (`Code` tracer docs). The tracer runs inside the parallel
  compiler's processes, so reads go to a public ETS table; `collected/0`
  returns them as the ordset of `{app, [key | path], return}` triplets Mix
  writes. A release validates them at boot (Config.Provider), so runtime
  config that contradicts a compiled-in value fails loudly instead of
  silently running with the stale value.
  """

  @table :rules_elixir_compile_env

  def start do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    tracers = Code.get_compiler_option(:tracers) || []
    Code.put_compiler_option(:tracers, Enum.uniq([__MODULE__ | tracers]))
    :ok
  end

  @doc false
  def trace({:compile_env, app, path, return}, _env) do
    :ets.insert(@table, {{app, path, return}})
    :ok
  end

  def trace(_event, _env), do: :ok

  @doc """
  The reads, sorted. Values the `.app` file could not hold (functions, pids,
  refs) are dropped: the file must stay `file:consult/1`-able, and such values
  could not be compared against runtime config anyway.
  """
  def collected do
    if :ets.whereis(@table) == :undefined do
      []
    else
      @table
      |> :ets.tab2list()
      |> Enum.map(fn {triplet} -> triplet end)
      |> Enum.filter(fn {_app, _path, return} -> consultable?(return) end)
      |> :ordsets.from_list()
    end
  end

  defp consultable?(term) when is_atom(term) or is_number(term) or is_binary(term), do: true
  defp consultable?(term) when is_tuple(term), do: term |> Tuple.to_list() |> consultable?()
  defp consultable?(term) when is_map(term), do: Enum.all?(term, fn {k, v} -> consultable?(k) and consultable?(v) end)
  defp consultable?([head | tail]), do: consultable?(head) and consultable?(tail)
  defp consultable?([]), do: true
  defp consultable?(_pid_port_ref_or_fun), do: false
end
