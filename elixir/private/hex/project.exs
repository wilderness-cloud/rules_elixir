# Evaluates a project's mix.exs in every Mix env and writes the dependencies it
# declares, as JSON: {env: {"deps": [...], "build_deps": [...]}}, each entry
# {"name", "path"} (path is null unless it is a path dependency).
#
#   erl ... -s elixir start_cli -extra project.exs <mix_deps.ex> <mix.exs> <out.json>
#
# Runs inside the hub's repository rule with the host BEAM toolchain. What
# counts as a dependency is RulesElixir.MixDeps, the module strict_deps uses.

[mix_deps, mix_exs, out] = System.argv()

Code.require_file(mix_deps)
File.cd!(Path.dirname(mix_exs))

Mix.start()
Mix.target(:host)
Mix.shell(Mix.Shell.Quiet)
Code.compiler_options(ignore_module_conflict: true)

entries = fn deps ->
  deps |> Enum.map(&%{"name" => &1.name, "path" => &1.path}) |> Enum.sort_by(& &1["name"])
end

envs =
  Map.new([:dev, :test, :prod], fn env ->
    System.put_env("MIX_ENV", Atom.to_string(env))
    Mix.env(env)

    # The whole file, not just project/0 again: a module attribute
    # (`@env Mix.env()`) is fixed when the module compiles.
    Code.compile_file(mix_exs)
    declared = RulesElixir.MixDeps.declared(Mix.Project.config()[:deps] || [], env, :host)
    Mix.Project.pop()

    {runtime, build} = Enum.split_with(declared, & &1.runtime?)
    {env, %{"deps" => entries.(runtime), "build_deps" => entries.(build)}}
  end)

File.write!(out, JSON.encode!(envs))
