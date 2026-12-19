defmodule RulesElixir.Digest do
  @moduledoc """
  `mix phx.digest`, as a library call: stage the static inputs (tracked
  priv/static plus the compiled bundles) into one tree and run
  `Phoenix.Digester.compile/3` over it — the function the Mix task wraps —
  producing fingerprinted copies, .gz siblings and cache_manifest.json.
  """

  import RulesElixir.Driver

  def run(spec) do
    ebins = add_code_paths(rooted_all(spec["code_paths"]))
    # The Digester reads :phoenix's app env (static_compressors), as under
    # `mix phx.digest` where the project's apps are loaded first.
    load_apps(ebins)
    {:ok, _} = Application.ensure_all_started(:logger)

    input = Path.join(System.tmp_dir!(), "rules_elixir_digest_#{System.pid()}")
    File.rm_rf!(input)

    for [src, rel] <- spec["inputs"] do
      target = Path.join(input, rel)
      src = rooted(src)

      if File.dir?(src) do
        File.mkdir_p!(target)
        File.cp_r!(src, target)
      else
        File.mkdir_p!(Path.dirname(target))
        File.cp!(src, target)
      end
    end

    out = rooted(spec["out"])
    File.mkdir_p!(out)

    result = apply(Phoenix.Digester, :compile, [input, out, true])
    File.rm_rf!(input)

    with {:error, reason} <- result, do: {:error, "phx.digest failed: #{inspect(reason)}"}
  end
end
