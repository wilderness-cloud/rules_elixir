defmodule RulesElixir.Consolidate do
  @moduledoc """
  Protocol consolidation over a closed set of applications — what
  `mix compile.protocols` does for `_build/<env>/lib`. The result is an ebin of
  consolidated protocol modules that releases and tests put *first* on the
  code path.
  """

  import RulesElixir.Driver

  def run(spec) do
    out = rooted(spec["out"])
    File.mkdir_p!(out)
    paths = add_code_paths(rooted_all(spec["code_paths"]))

    for protocol <- Protocol.extract_protocols(paths) do
      impls = Protocol.extract_impls(protocol, paths)
      # The protocol module must be loaded from its unconsolidated beam.
      Code.ensure_loaded!(protocol)

      case Protocol.consolidate(protocol, impls) do
        {:ok, binary} ->
          File.write!(Path.join(out, "#{Atom.to_string(protocol)}.beam"), binary)

        {:error, :not_a_protocol} ->
          :ok

        {:error, :no_beam_info} ->
          IO.warn("#{inspect(protocol)} has no debug info; left unconsolidated")
      end
    end

    :ok
  end
end
