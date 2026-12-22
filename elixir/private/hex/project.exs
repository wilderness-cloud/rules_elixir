# Evaluates a project's mix.exs in every Mix env, and its .formatter.exs, and
# writes as JSON what a BUILD file would otherwise repeat:
#
#   {env: {"deps": [...], "build_deps": [...], "project": {...}},
#    "formatter": {"import_deps": [...], "plugins": bool, "srcs": [...]} | null}
#
# Each dependency is {"name", "path"} (path is null unless it is a path
# dependency). "project" holds the app, its version and application/0, the
# paths Mix compiles and tests, and its custom Mix compilers. The formatter's
# "srcs" are its :inputs (and each :subdirectories' .formatter.exs and files)
# as Bazel glob patterns.
#
#   erl ... -s elixir start_cli -extra project.exs <mix_deps.ex> <mix.exs> <out.json> [<.formatter.exs>]
#
# Runs inside the hub's repository rule with the host BEAM toolchain. What
# counts as a dependency is RulesElixir.MixDeps, the module strict_deps uses.

[mix_deps, mix_exs, out | rest] = System.argv()
formatter_exs = List.first(rest)

Code.require_file(mix_deps)
File.cd!(Path.dirname(mix_exs))

Mix.start()
Mix.target(:host)
Mix.shell(Mix.Shell.Quiet)
Code.compiler_options(ignore_module_conflict: true)

etf = fn term -> term |> :erlang.term_to_binary() |> Base.encode64() end

entries = fn deps ->
  deps |> Enum.map(&%{"name" => &1.name, "path" => &1.path}) |> Enum.sort_by(& &1["name"])
end

builtin_compilers = Mix.compilers()

project = fn config, mod ->
  application = if function_exported?(mod, :application, 0), do: mod.application(), else: []

  %{
    "app" => to_string(config[:app]),
    "version" => to_string(config[:version] || "0.0.0"),
    "elixirc_paths" => config[:elixirc_paths] || ["lib"],
    "erlc_paths" => config[:erlc_paths] || ["src"],
    "test_paths" => config[:test_paths] || ["test"],
    "app_spec_etf" => etf.(application),
    "elixirc_opts_etf" => etf.(config[:elixirc_options] || []),
    "erlc_opts_etf" => etf.(config[:erlc_options] || [:debug_info]),
    # `compilers: [:phoenix_live_view] ++ Mix.compilers()` → ["phoenix_live_view"]
    "compilers" => Enum.map((config[:compilers] || builtin_compilers) -- builtin_compilers, &to_string/1)
  }
end

envs =
  Map.new([:dev, :test, :prod], fn env ->
    System.put_env("MIX_ENV", Atom.to_string(env))
    Mix.env(env)

    # The whole file, not just project/0 again: a module attribute
    # (`@env Mix.env()`) is fixed when the module compiles.
    Code.compile_file(mix_exs)
    config = Mix.Project.config()
    declared = RulesElixir.MixDeps.declared(config[:deps] || [], env, :host)
    facts = project.(config, Mix.Project.get!())
    Mix.Project.pop()

    {runtime, build} = Enum.split_with(declared, & &1.runtime?)
    {Atom.to_string(env), %{"deps" => entries.(runtime), "build_deps" => entries.(build), "project" => facts}}
  end)

# A Path.wildcard pattern as Bazel glob patterns matching at least the same
# files: braces expanded, `?` and `[...]` widened to `*`. Patterns that leave
# the project (absolute, or through ..) are dropped. The format check itself
# still selects files by the real :inputs, so a wider glob changes nothing.
defmodule BazelGlob do
  def from_wildcard(pattern) do
    for expanded <- braces(pattern), glob = sanitize(expanded), glob != nil, do: glob
  end

  defp braces(pattern) do
    case Regex.run(~r/\{([^{}]*)\}/, pattern, return: :index) do
      nil ->
        [pattern]

      [{start, len}, {inner_start, inner_len}] ->
        prefix = binary_part(pattern, 0, start)
        suffix = binary_part(pattern, start + len, byte_size(pattern) - start - len)

        pattern
        |> binary_part(inner_start, inner_len)
        |> String.split(",")
        |> Enum.flat_map(&braces(prefix <> &1 <> suffix))
    end
  end

  defp sanitize(pattern) do
    pattern = pattern |> String.replace("?", "*") |> String.replace(~r/\[[^\]]*\]/, "*")

    segments =
      pattern
      |> String.split("/", trim: true)
      |> Enum.reject(&(&1 == "."))
      |> Enum.flat_map(fn
        "**" -> ["**"]
        # Bazel takes ** only as a whole segment: lib/**.ex → lib/**/*.ex
        seg -> if String.contains?(seg, "**"), do: ["**", String.replace(seg, "**", "*")], else: [seg]
      end)
      # **/** is one **.
      |> Enum.reduce([], fn
        "**", ["**" | _] = acc -> acc
        seg, acc -> [seg | acc]
      end)
      |> Enum.reverse()

    if String.starts_with?(pattern, "/") or ".." in segments or segments == [],
      do: nil,
      else: Enum.join(segments, "/")
  end
end

# `mix format` evaluates .formatter.exs in the dev env.
formatter =
  if formatter_exs do
    System.put_env("MIX_ENV", "dev")
    Mix.env(:dev)
    {opts, _binding} = Code.eval_file(formatter_exs)

    subdirectory_srcs =
      for sub <- List.wrap(opts[:subdirectories]),
          pattern <- [sub <> "/.formatter.exs", sub <> "/**"],
          do: pattern

    %{
      "import_deps" => opts[:import_deps] |> List.wrap() |> Enum.map(&to_string/1),
      "plugins" => List.wrap(opts[:plugins]) != [],
      "srcs" =>
        [".formatter.exs" | List.wrap(opts[:inputs]) ++ subdirectory_srcs]
        |> Enum.flat_map(&BazelGlob.from_wildcard/1)
        |> Enum.uniq()
    }
  end

File.write!(out, JSON.encode!(Map.put(envs, "formatter", formatter)))
