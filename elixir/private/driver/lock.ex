defmodule RulesElixir.Lock do
  @moduledoc """
  `mix deps.unlock --check-unused` as a Bazel test: fails when mix.lock holds
  entries no dependency path reaches — what `mix deps.unlock --unused` (in
  every app's precommit) would remove.

  Mix's definition (`Mix.Tasks.Deps.Unlock`): a lock entry is used when
  `Mix.Dep.Converger.converge([])` reaches it. That converges the tree across
  *all* envs (`only:` ignored), follows path deps into their own mix.exs
  (evaluated in :prod, as Mix loads dependencies), and includes an optional
  dependency only when something requires it non-optionally.

  Converging needs the Hex SCM and a deps/ tree; Bazel already has the
  graph. Each package repo of the lock's hub exports `rules_elixir.json` —
  its dependencies and which are optional (from mix.lock for Hex packages,
  from the package's mix.exs for git ones) — and this walks it.
  """

  import RulesElixir.Driver

  def run(spec) do
    start_mix("dev", nil, nil)

    lock = read_lock(rooted(spec["lockfile"]))
    graph = load_graph(rooted_all(spec["graph"]))

    roots =
      deps_of(rooted(spec["mix_exs"]), :dev, root?: true) ++
        Enum.flat_map(rooted_all(spec["path_deps"]), &deps_of(&1, :prod, root?: false))

    reached = walk(roots, graph, MapSet.new())

    unused =
      lock
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&MapSet.member?(reached, &1))
      |> Enum.sort()

    case unused do
      [] ->
        IO.puts("rules_elixir: all #{map_size(lock)} mix.lock entries are in use")
        :ok

      _ ->
        {:error,
         "mix.lock holds #{length(unused)} unused entr#{if length(unused) == 1, do: "y", else: "ies"}: " <>
           Enum.join(unused, ", ") <> " — run `mix deps.unlock --unused` in #{spec["project_dir"]}"}
    end
  end

  # As Mix.Dep.Lock.read/1 does: the lock's `"name": {...}` keys are quoted
  # keywords (atoms), which the parser would otherwise warn about one by one.
  defp read_lock(lockfile) do
    opts = [file: lockfile, emit_warnings: false]
    quoted = lockfile |> File.read!() |> Code.string_to_quoted!(opts)
    {%{} = lock, _binding} = Code.eval_quoted(quoted, [], opts)
    lock
  end

  # The dependency names a mix.exs declares. The root's deps count in every
  # env and even when optional (the root uses them); a path dependency's own
  # deps are evaluated in :prod, its dev/test-only ones skipped.
  defp deps_of(mix_exs, env, root?: root?) do
    Mix.env(env)
    Code.compiler_options(ignore_module_conflict: true)
    [{module, _} | _] = Code.compile_file(mix_exs)

    for dep <- module.project()[:deps] || [],
        {name, opts} = normalize(dep),
        root? or (prod?(opts) and not Keyword.get(opts, :optional, false)),
        do: to_string(name)
  after
    Mix.env(:dev)
  end

  defp normalize({name, opts}) when is_list(opts), do: {name, opts}
  defp normalize({name, _requirement}), do: {name, []}
  defp normalize({name, _requirement, opts}), do: {name, opts}

  defp prod?(opts) do
    case Keyword.fetch(opts, :only) do
      {:ok, only} -> :prod in List.wrap(only)
      :error -> true
    end
  end

  defp load_graph(files) do
    Map.new(files, fn file ->
      %{"app" => app, "deps" => deps, "optional" => optional} = file |> File.read!() |> JSON.decode!()
      {app, deps -- optional}
    end)
  end

  defp walk([], _graph, reached), do: reached

  defp walk([app | rest], graph, reached) do
    if MapSet.member?(reached, app) do
      walk(rest, graph, reached)
    else
      walk(Map.get(graph, app, []) ++ rest, graph, MapSet.put(reached, app))
    end
  end
end
