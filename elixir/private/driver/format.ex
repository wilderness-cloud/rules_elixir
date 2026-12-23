defmodule RulesElixir.Format do
  @moduledoc """
  `mix format` as Bazel targets: `--check-formatted` as a test (`run/1`,
  elixir_format_test), and writing the files back under `bazel run` (`fix/1`,
  elixir_format_fix).

  Both build the per-file formatter the same way, from Mix itself:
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

  The files are the `.formatter.exs` `:inputs` (minus `:excludes`, plus each
  subdirectory's inputs) that are present in the target's runfiles: its
  `srcs`. The test reports unformatted files with Mix's own diff. The fix
  formats the same files, but reads and writes each in the workspace
  (`$BUILD_WORKSPACE_DIRECTORY`, which `bazel run` sets), never through the
  runfiles, and prints those it changed. A file that fails to format (it
  doesn't parse, a plugin raises) is named, as `mix format` names it, and
  fails the target once the others are done.
  """

  import RulesElixir.Driver

  @doc "`mix format --check-formatted`: elixir_format_test."
  def run(spec) do
    with {:ok, root, files, opts} <- setup(spec, :check) do
      results = for file <- files, input = File.read!(file), do: {file, input, format(file, input, opts)}
      unformatted = for {file, input, {:ok, output}} <- results, input != output, do: {file, input, output}

      for {file, input, output} <- unformatted do
        IO.puts(:stderr, "\n" <> Path.relative_to(file, root))
        IO.puts(:stderr, Mix.Tasks.Format.text_diff_format(input, output))
      end

      failed = report_failed(results, root)

      problems =
        [
          unformatted != [] &&
            "#{length(unformatted)} of #{length(files)} file(s) are not formatted — " <> how_to_fix(spec),
          failed > 0 && "#{failed} of #{length(files)} file(s) could not be formatted"
        ]
        |> Enum.filter(& &1)

      if problems == [] do
        IO.puts("rules_elixir: #{length(files)} file(s) formatted")
        :ok
      else
        {:error, Enum.join(problems, "; ")}
      end
    end
  end

  @doc "`mix format`, writing into the workspace: elixir_format_fix."
  def fix(spec) do
    with {:ok, workspace} <- workspace(spec),
         {:ok, _root, files, opts} <- setup(spec, :fix) do
      # Each file the test checks, as it is in the workspace now: its path
      # under the main repository's runfiles is its path in the workspace.
      # (A file from another repository, outside them, isn't the workspace's.)
      results =
        for file <- files,
            rel = Path.relative_to(file, execroot(), force: true),
            hd(Path.split(rel)) != "..",
            target = Path.join(workspace, rel),
            File.regular?(target) do
          input = File.read!(target)
          {target, input, format(file, input, opts)}
        end

      changed =
        for {target, input, {:ok, output}} <- results, input != output do
          File.write!(target, output)
          IO.puts(Path.relative_to(target, workspace))
          target
        end

      failed = report_failed(results, workspace)

      cond do
        failed > 0 ->
          {:error, "#{failed} of #{length(files)} file(s) could not be formatted"}

        changed == [] ->
          IO.puts("rules_elixir: #{length(files)} file(s) already formatted in #{where(spec)}")
          :ok

        true ->
          IO.puts("rules_elixir: formatted #{length(changed)} of #{length(files)} file(s) in #{where(spec)}")
          :ok
      end
    end
  end

  # What both do before formatting anything, as `mix format` does: the code
  # path (plugins and the deps they call), the project's mix.exs and config,
  # then the formatter's options and files.
  defp setup(spec, mode) do
    ebins = add_code_paths(rooted_all(spec["code_paths"]))
    load_apps(ebins)
    start_mix("dev", rooted(spec["mix_exs"]), nil)
    # Mix runs `loadconfig` before every task; formatter plugins read it.
    load_config(spec["config"] && Map.update(spec["config"], "entry", nil, &rooted/1))

    root = rooted(spec["project_dir"])
    File.cd!(root)

    with :ok <- dot_formatter_listed(spec),
         :ok <- spark_dsls_loadable(mode) do
      deps_paths = Map.new(spec["deps_paths"] || %{}, fn {dep, dir} -> {String.to_atom(dep), rooted(dir)} end)

      opts = [
        root: root,
        dot_formatter: Path.join(root, ".formatter.exs"),
        deps_paths: deps_paths,
        plugin_loader: & &1
      ]

      {:ok, root, inputs(root) |> Enum.uniq() |> Enum.sort(), opts}
    end
  end

  # `file` (in the runfiles) picks the formatter: its subdirectory's
  # .formatter.exs, the plugin for its extension. `input` is what it formats.
  defp format(file, input, opts) do
    {formatter, _opts} = Mix.Tasks.Format.formatter_for_file(file, opts)

    try do
      {:ok, formatter.(input)}
    rescue
      exception -> {:error, Exception.message(exception)}
    end
  end

  defp report_failed(results, dir) do
    failed = for {file, _input, {:error, message}} <- results, do: {file, message}

    for {file, message} <- failed do
      IO.puts(:stderr, "mix format failed for file: #{Path.relative_to(file, dir)}\n#{message}")
    end

    length(failed)
  end

  defp how_to_fix(spec) do
    mix = "`mix format` in #{where(spec)}"

    case spec["fix_target"] do
      target when target in [nil, ""] -> "run " <> mix
      target -> "`bazel run #{target}` writes them back (or #{mix})"
    end
  end

  defp where(%{"project_dir" => "."}), do: "the workspace root"
  defp where(%{"project_dir" => dir}), do: dir

  # `bazel run` runs the target from its runfiles, and says where the
  # workspace is. Only the main repository's files are there to rewrite.
  defp workspace(spec) do
    case System.get_env("BUILD_WORKSPACE_DIRECTORY") do
      dir when dir in [nil, ""] ->
        {:error, "elixir_format_fix writes into the workspace: run it with `bazel run`"}

      dir ->
        if String.starts_with?(spec["project_dir"], "..") do
          {:error, "#{spec["project_dir"]} is in an external repository, not the workspace: nothing to fix there"}
        else
          {:ok, dir}
        end
    end
  end

  defp dot_formatter_listed(spec) do
    if File.regular?(".formatter.exs") do
      :ok
    else
      {:error,
       "#{spec["project_dir"]}/.formatter.exs is not in srcs. Bazel's glob only matches a " <>
         ~s(file starting with "." when the pattern does too, so "*.exs" misses it: list ) <>
         ~s(".formatter.exs" in srcs, and each subdirectory's.)}
    end
  end

  # Spark.Formatter calls each DSL `config :spark, :formatter` names. If one
  # won't load, it runs `mix compile` instead. Here that means Mix fetching
  # Hex at a prompt nobody can answer, so name the missing DSLs up front.
  defp spark_dsls_loadable(mode) do
    missing =
      if Code.ensure_loaded?(Spark.Formatter) do
        for {key, _} <- Application.get_env(:spark, :formatter, []),
            key != :remove_parens?,
            dsl = Module.concat([key]),
            not Code.ensure_loaded?(dsl),
            do: dsl
      else
        []
      end

    {what, rule} =
      case mode do
        :check -> {"this test", "elixir_format_test"}
        :fix -> {"this target", "elixir_format_fix"}
      end

    if missing == [] do
      :ok
    else
      {:error,
       "config :spark, :formatter names #{Enum.map_join(missing, ", ", &inspect/1)}, which " <>
         "#{what} can't load. `mix format` loads every dep before it runs plugins: give " <>
         "#{rule} the apps that define them in deps (deps = mix_deps() is what Mix loads)."}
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
