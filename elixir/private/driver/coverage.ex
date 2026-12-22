defmodule RulesElixir.Coverage do
  @moduledoc """
  `bazel coverage` for ExUnit — `mix test --cover`, speaking Bazel's protocol.

  Bazel's collect_coverage.sh runs the test with COVERAGE=1, an absolute
  COVERAGE_MANIFEST (the instrumented source files —
  `--instrumentation_filter` already applied) and COVERAGE_DIR, then runs the
  LCOV merger over every `*.dat` file it finds in COVERAGE_DIR.

    1. `start/1`, before any app code runs: cover-compile every module of the
       candidate ebins (the apps the filter selected, computed by the rule)
       whose source is in the manifest, skipping mix.exs
       `test_coverage: [ignore_modules: [...]]` (atoms or regexes, as Mix
       accepts). Beams carry debug info, so nothing is rebuilt.
    2. `export/1`, after ExUnit.run/0: per-line call counts from :cover,
       grouped by source file (nested modules share one), written as LCOV.

  Source paths come from each module's debug info — execroot-relative after
  RulesElixir.Reproducible, i.e. exactly the manifest's paths and what LCOV's
  `SF:` lines need for genhtml or a coverage service to find the files.

  `baseline/1` is the same with nothing run: every line an app's modules
  could execute, at 0 calls. Bazel merges each instrumented app's baseline
  into the combined report, so an app no test touches shows at 0% instead of
  being missing. The lines are cover's own, so they match the tests' report.
  """

  import RulesElixir.Driver

  def start([]), do: nil

  def start(ebins) do
    with "1" <- System.get_env("COVERAGE"),
         manifest when is_binary(manifest) <- System.get_env("COVERAGE_MANIFEST"),
         dir when is_binary(dir) <- System.get_env("COVERAGE_DIR") do
      instrumented = manifest |> File.read!() |> String.split("\n", trim: true)
      modules = instrument(ebins, instrumented)
      IO.puts(:stderr, "rules_elixir: coverage: #{length(modules)} module(s) cover-compiled")
      %{dir: dir, modules: modules}
    else
      _ -> nil
    end
  end

  def export(nil), do: :ok

  def export(%{dir: dir, modules: modules}) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "elixir_coverage.dat"), lcov(modules))
    :ok
  end

  @doc "Writes the baseline LCOV of one app (an action; see the moduledoc)."
  def baseline(spec) do
    start_mix(spec["mix_env"], rooted(spec["mix_exs"]), nil, spec["parent_env"])
    modules = instrument([rooted(spec["ebin"])], spec["sources"])
    File.write!(rooted(spec["out"]), lcov(modules))
    :ok
  end

  # Cover-compiles the modules in `ebins` whose source is one of `sources`,
  # less mix.exs's ignore_modules. Returns [{module, source}].
  defp instrument(ebins, sources) do
    instrumented = MapSet.new(sources)
    by_basename = Enum.group_by(sources, &Path.basename/1)
    ignore = ignore_modules()
    {:ok, _} = start_cover()

    for ebin <- ebins,
        beam <- Path.wildcard(Path.join(to_string(ebin), "*.beam")),
        {module, recorded} = module_source(beam),
        source = resolve(recorded, instrumented, by_basename),
        source != nil,
        not ignored?(module, ignore),
        compiled?(beam, module),
        do: {module, source}
  end

  # Per-line call counts from :cover, grouped by source file (nested modules
  # share one), as LCOV.
  defp lcov(modules) do
    by_source =
      Enum.reduce(modules, %{}, fn {module, source}, acc ->
        {:ok, lines} = :cover.analyse(module, :calls, :line)

        Enum.reduce(lines, acc, fn
          {{^module, line}, calls}, acc when line > 0 ->
            Map.update(acc, source, %{line => calls}, &Map.update(&1, line, calls, fn c -> c + calls end))

          _, acc ->
            acc
        end)
      end)

    for {source, lines} <- Enum.sort(by_source) do
      hit = Enum.count(lines, fn {_line, calls} -> calls > 0 end)

      [
        "SF:#{source}\n",
        for({line, calls} <- Enum.sort(lines), do: "DA:#{line},#{calls}\n"),
        "LF:#{map_size(lines)}\nLH:#{hit}\nend_of_record\n"
      ]
    end
  end

  # :cover may already be running if a test helper started it.
  defp start_cover do
    case :cover.start() do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
    end
  end

  defp compiled?(beam, module) do
    case :cover.compile_beam(String.to_charlist(beam)) do
      {:ok, ^module} ->
        true

      {:error, reason} ->
        IO.puts(:stderr, "rules_elixir: coverage: skipping #{inspect(module)}: #{inspect(reason)}")
        false
    end
  end

  # Elixir debug info records the execroot-relative path. Erlang modules are
  # compiled :deterministic, which reduces the recorded file to its basename —
  # unambiguous, since an Erlang module's name is its file's basename and two
  # modules of one name cannot share a VM.
  defp resolve(nil, _instrumented, _by_basename), do: nil

  defp resolve(recorded, instrumented, by_basename) do
    cond do
      MapSet.member?(instrumented, recorded) -> recorded
      not String.contains?(recorded, "/") -> with [path] <- Map.get(by_basename, recorded), do: path, else: (_ -> nil)
      true -> nil
    end
  end

  # The source a module was compiled from, from its debug info: Elixir records
  # it as `file`, Erlang as the first -file attribute of the abstract code.
  defp module_source(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:debug_info]) do
      {:ok, {module, [debug_info: {:debug_info_v1, _backend, {:elixir_v1, %{file: file}, _}}]}} ->
        {module, to_string(file)}

      {:ok, {module, [debug_info: {:debug_info_v1, _backend, {forms, _opts}}]}} when is_list(forms) ->
        file = Enum.find_value(forms, fn
          {:attribute, _, :file, {file, _line}} -> to_string(file)
          _ -> nil
        end)

        {module, file}

      _ ->
        {nil, nil}
    end
  end

  defp ignore_modules do
    if Mix.Project.get() do
      Mix.Project.config() |> Keyword.get(:test_coverage, []) |> Keyword.get(:ignore_modules, [])
    else
      []
    end
  end

  defp ignored?(module, patterns) do
    Enum.any?(patterns, fn
      %Regex{} = regex -> Regex.match?(regex, inspect(module))
      other -> other == module
    end)
  end
end
