defmodule RulesElixir.DepsCheck do
  @moduledoc """
  Keeps a BUILD file's deps honest against the project's own mix.exs.

  A BUILD file's `deps` / `build_deps` mirror mix.exs per Mix env. Drift is
  not always a compile error: a dependency referenced only from a supervision
  tree compiles with a warning and then crashes the *release* at boot, and a
  `runtime: false` tool listed under `deps` ships in (and is started by) the
  release. So `elixir_app(strict_deps = True)` — the default — compares, in
  every env the app is compiled for, the dependencies mix.exs declares for
  that env (RulesElixir.MixDeps) with the ones Bazel was given: `runtime:
  false` deps belong in `build_deps`, the rest in `deps`.

  `deps = mix_deps()` from the lock's `mix.bzl` is derived from the same
  reading, so there it only catches deps added by hand on top. Generated Hex
  BUILD files are derived from mix.lock and opt out.
  """

  def check!(spec) do
    env = Mix.env()
    declared = declared(Mix.Project.config()[:deps] || [], env)

    runtime = MapSet.new(spec["deps_apps"] || [], &String.to_atom/1)
    build = MapSet.new(spec["build_deps_apps"] || [], &String.to_atom/1)
    given = MapSet.union(runtime, build)

    problems =
      Enum.flat_map(Enum.sort(declared), fn {app, runtime?} ->
        cond do
          not MapSet.member?(given, app) ->
            ["#{app} is a dependency in mix.exs but missing from the BUILD target " <>
               "(add it to #{if runtime?, do: "deps", else: "build_deps"})"]

          runtime? and MapSet.member?(build, app) ->
            ["#{app} is a runtime dependency in mix.exs but listed in build_deps — " <>
               "it would be missing from the .app and the release (move it to deps)"]

          not runtime? and MapSet.member?(runtime, app) ->
            ["#{app} is `runtime: false` in mix.exs but listed in deps — " <>
               "it would be started by and shipped in the release (move it to build_deps)"]

          true ->
            []
        end
      end) ++
        for app <- Enum.sort(MapSet.to_list(given)), not Map.has_key?(declared, app) do
          "#{app} is listed in the BUILD target but is not a dependency in mix.exs for MIX_ENV=#{env}"
        end

    case problems do
      [] ->
        :ok

      _ ->
        {:error,
         """
         BUILD deps for #{spec["app"]} (MIX_ENV=#{env}) disagree with #{Path.relative_to_cwd(Mix.Project.project_file())}:

         #{Enum.map_join(problems, "\n", &("  * " <> &1))}

         What mix.exs declares in every env (fix all three at once):

         #{per_env_summary()}

         The BUILD file mirrors mix.exs per env: `only: :test` deps go in the
         test branch of a select on @wilderness_rules_elixir//elixir/settings:test, and
         `runtime: false` deps go in build_deps. To derive both instead, give
         elixir.lock(...) a mix_exs and use mix_deps() / mix_build_deps() from
         the lock's mix.bzl. Set strict_deps = False only if the difference is
         deliberate.
         """}
    end
  end

  # {app => runtime?} for the deps mix.exs declares in `env`.
  defp declared(deps, env) do
    deps
    |> RulesElixir.MixDeps.declared(env, Mix.target())
    |> Map.new(&{&1.app, &1.runtime?})
  end

  # deps/0 is plain code that may branch on Mix.env() (`runtime: Mix.env() ==
  # :dev`), so it is re-evaluated per env rather than read from the cached
  # project config.
  defp per_env_summary do
    module = Mix.Project.get!()
    current = Mix.env()

    try do
      Enum.map_join([:dev, :test, :prod], "\n", fn env ->
        Mix.env(env)
        {runtime, build} = declared(module.project()[:deps] || [], env) |> Enum.split_with(&elem(&1, 1))
        names = fn list -> list |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.join(", ") end
        "  #{env}:\n    deps:       #{names.(runtime)}\n    build_deps: #{names.(build)}"
      end)
    after
      Mix.env(current)
    end
  end
end
