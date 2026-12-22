defmodule RulesElixir.Format do
  @moduledoc """
  `mix format --check-formatted` as a Bazel test.

  The per-file formatter comes from Mix itself:
  `Mix.Tasks.Format.formatter_for_file/2` with the two seams Mix exposes for
  exactly this (since 1.18) —

    * `deps_paths:` where each `import_deps` package lives (its
      `.formatter.exs` exports `locals_without_parens`): the Hex package
      repos, instead of Mix's deps/ tree;
    * `plugin_loader:` plugins (Phoenix.LiveView.HTMLFormatter) are already
      on the code path, compiled by Bazel, so nothing is compiled here;

  and `dot_formatter:` as an absolute path, which also keeps Mix from
  writing its formatter manifest into the read-only runfiles. The project's
  config is loaded first (MIX_ENV=dev), as Mix loads it before any task, so
  plugins configured there (`config :spark, :formatter`) behave. Sub-directory
  `.formatter.exs` files (`subdirectories:`), sigil and extension plugins all
  resolve as under `mix format`.

  The files checked are the `.formatter.exs` `:inputs` (minus `:excludes`,
  plus each subdirectory's inputs) that are present in the test's runfiles.
  Unformatted files are reported with Mix's own diff.
  """

  import RulesElixir.Driver

  def run(spec) do
    ebins = add_code_paths(rooted_all(spec["code_paths"]))
    load_apps(ebins)
    start_mix("dev", rooted(spec["mix_exs"]), nil)
    # Mix runs `loadconfig` before every task; formatter plugins read it.
    load_config(spec["config"] && Map.update(spec["config"], "entry", nil, &rooted/1))

    root = rooted(spec["project_dir"])
    File.cd!(root)

    if File.regular?(".formatter.exs") do
      check(spec, root)
    else
      {:error,
       "#{spec["project_dir"]}/.formatter.exs is not in srcs. Bazel's glob only matches a " <>
         ~s(file starting with "." when the pattern does too, so "*.exs" misses it: list ) <>
         ~s(".formatter.exs" in srcs, and each subdirectory's.)}
    end
  end

  defp check(spec, root) do
    dot_formatter = Path.join(root, ".formatter.exs")
    deps_paths = Map.new(spec["deps_paths"] || %{}, fn {dep, dir} -> {String.to_atom(dep), rooted(dir)} end)
    opts = [root: root, dot_formatter: dot_formatter, deps_paths: deps_paths, plugin_loader: & &1]

    files = inputs(root) |> Enum.uniq() |> Enum.sort()

    unformatted =
      for file <- files,
          {formatter, _opts} = Mix.Tasks.Format.formatter_for_file(file, opts),
          input = File.read!(file),
          output = formatter.(input),
          input != output,
          do: {file, input, output}

    case unformatted do
      [] ->
        IO.puts("rules_elixir: #{length(files)} file(s) formatted")
        :ok

      _ ->
        for {file, input, output} <- unformatted do
          IO.puts(:stderr, "\n" <> Path.relative_to(file, root))
          IO.puts(:stderr, Mix.Tasks.Format.text_diff_format(input, output))
        end

        {:error,
         "#{length(unformatted)} of #{length(files)} file(s) are not formatted — run `mix format` in " <>
           spec["project_dir"]}
    end
  end

  # The files `mix format` (no arguments) would format: :inputs minus
  # :excludes, recursing into :subdirectories that carry a .formatter.exs.
  defp inputs(dir) do
    {opts, _} = Code.eval_file(Path.join(dir, ".formatter.exs"))

    excluded =
      opts[:excludes]
      |> List.wrap()
      |> Enum.flat_map(&Path.wildcard(Path.expand(&1, dir), match_dot: true))
      |> MapSet.new()

    own =
      for input <- List.wrap(opts[:inputs]),
          file <- Path.wildcard(Path.expand(input, dir), match_dot: true),
          File.regular?(file),
          file not in excluded,
          do: file

    subs =
      for sub <- List.wrap(opts[:subdirectories]),
          sub_dir <- Path.wildcard(Path.expand(sub, dir)),
          File.regular?(Path.join(sub_dir, ".formatter.exs")),
          do: sub_dir

    own ++ Enum.flat_map(subs, &inputs/1)
  end
end
