defmodule RulesElixir.Test do
  @moduledoc """
  Runs ExUnit as a Bazel test — the moral equivalent of `mix test`, minus Mix:

    1. Mix process state (env :test), the app's compile-time config for :test,
       then config/runtime.exs over it
    2. consolidated protocols first on the code path, then every lib dir
    3. load the applications; unless `no_start`, stop Logger, as
       `mix app.start` does, so that it starts again with `config :logger`
       as a dependency of what starts next (`ecto_repos`' setup, the app).
       Under `no_start` it keeps the defaults it booted with, as under
       `mix test --no-start`
    4. create + migrate `ecto_repos`, then start the application under test
       (unless `no_start`)
    5. require test_helper.exs (with ExUnit autorun forced off), then the
       test files, then ExUnit.run/0

  Bazel test-encyclopedia integration:
    * XML_OUTPUT_FILE        → JUnit XML (RulesElixir.JUnitFormatter)
    * TEST_TOTAL_SHARDS/
      TEST_SHARD_INDEX       → files partitioned across shards (stable hash),
                               TEST_SHARD_STATUS_FILE touched
    * TESTBRIDGE_TEST_ONLY   → `bazel test --test_filter=...`: a test file
                               path (optionally `:line`) or a tag filter
                               `tag:value`
    * TEST_RANDOM_SEED       → ExUnit seed (`--runs_per_test` reproducible)
    * TEST_TMPDIR            → TMPDIR
    * COVERAGE=1 (`bazel coverage`) → RulesElixir.Coverage: cover-compile the
                               instrumented apps, LCOV into $COVERAGE_DIR
  """

  import RulesElixir.Driver

  def run(spec, extra_args) do
    if tmp = System.get_env("TEST_TMPDIR"), do: System.put_env("TMPDIR", tmp)
    for {k, v} <- spec["env_vars"] || %{}, do: System.put_env(k, v)

    app = String.to_atom(spec["app"])
    project_dir = rooted(spec["project_dir"])
    consolidated = rooted(spec["consolidated"])
    code_paths = rooted_all(spec["code_paths"])
    config = spec["config"] && Map.update(spec["config"], "entry", nil, &rooted/1)

    # Consolidated protocols must shadow the per-app unconsolidated beams.
    ebins = add_code_paths(code_paths)
    if consolidated, do: :code.add_patha(String.to_charlist(consolidated))

    env = spec["mix_env"] || "test"
    start_mix(env, rooted(spec["mix_exs"]), nil)
    load_config(config)
    load_runtime_config(rooted(spec["runtime_config"]), env)
    load_apps(ebins)

    # Before anything runs app code, so every process executes the
    # cover-compiled modules (no-op outside `bazel coverage`).
    coverage = RulesElixir.Coverage.start(rooted_all(spec["coverage_ebins"]))

    File.cd!(project_dir)

    # As `mix app.start` does before starting the app. Here it comes before
    # the repos' setup too: ecto_sql, which needs :logger, starts it again,
    # so creating and migrating them logs at the configured level.
    unless spec["no_start"], do: stop_logger()

    for repo <- spec["ecto_repos"] || [], do: setup_repo(Module.concat([repo]))

    unless spec["no_start"] do
      case Application.ensure_all_started(app) do
        {:ok, _} -> :ok
        {:error, reason} -> fail("could not start #{app}: #{inspect(reason)}")
      end
    end

    files = rooted_all(spec["test_files"]) |> shard() |> filter_files()

    Application.put_env(:ex_unit, :autorun, false)

    formatters =
      [ExUnit.CLIFormatter] ++
        if System.get_env("XML_OUTPUT_FILE"), do: [RulesElixir.JUnitFormatter], else: []

    ExUnit.start(
      autorun: false,
      formatters: formatters,
      seed: seed(),
      colors: [enabled: false]
    )

    if helper = rooted(spec["test_helper"]), do: Code.require_file(helper)
    # test_helper.exs normally calls ExUnit.start/0 again; keep ours.
    ExUnit.configure(autorun: false, formatters: formatters)

    # Command-line filters merge on top of whatever test_helper.exs configured
    # (`ExUnit.configure(exclude: [:integration])`), as `mix test` does.
    filters = tag_filters(extra_args)
    config = ExUnit.configuration()

    ExUnit.configure(
      include: Keyword.get(config, :include, []) ++ Keyword.get(filters, :include, []),
      exclude: Keyword.get(config, :exclude, []) ++ Keyword.get(filters, :exclude, [])
    )

    # A test file that fails to compile must fail the target: require/2
    # *returns* the errors (already printed), and the files that did compile
    # would otherwise run and report green.
    case Kernel.ParallelCompiler.require(files, return_diagnostics: true) do
      {:ok, _modules, _diagnostics} ->
        ExUnit.Server.modules_loaded(false)
        %{failures: failures, total: total} = ExUnit.run()
        RulesElixir.Coverage.export(coverage)

        cond do
          failures > 0 -> {:error, 1}
          total == 0 and files != [] and spec["allow_empty"] != true -> {:error, "no tests ran"}
          true -> :ok
        end

      {:error, errors, _diagnostics} ->
        {:error, "test files failed to compile (#{length(errors)} error(s), above); no tests were run"}
    end
  end

  # `mix ecto.create` + `mix ecto.migrate`, as library calls (the driver is
  # compiled without Ecto, hence apply/3). Migrations come from the repo's
  # priv dir inside the compiled app — the same files a release migrates with.
  defp setup_repo(repo) do
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    storage_up(repo, repo.__adapter__(), 60)

    migrate = fn r -> apply(Ecto.Migrator, :run, [r, :up, [all: true, log: false]]) end

    case apply(Ecto.Migrator, :with_repo, [repo, migrate]) do
      {:ok, _, _} -> :ok
      {:error, reason} -> fail("could not migrate #{inspect(repo)}: #{inspect(reason)}")
    end
  end

  # A service counts as up once its port accepts TCP, which CockroachDB does a
  # moment before it serves SQL. Retry for up to `attempts` seconds rather than
  # fail the suite on that race; a real configuration error still fails, just
  # a minute later and with the adapter's own message.
  defp storage_up(repo, adapter, attempts) do
    case adapter.storage_up(repo.config()) do
      :ok ->
        :ok

      {:error, :already_up} ->
        :ok

      {:error, _reason} when attempts > 1 ->
        Process.sleep(1_000)
        storage_up(repo, adapter, attempts - 1)

      {:error, reason} ->
        fail("could not create the database for #{inspect(repo)}: #{inspect(reason)}")
    end
  end

  defp seed do
    case System.get_env("TEST_RANDOM_SEED") do
      nil -> :rand.uniform(999_999)
      s -> String.to_integer(s)
    end
  end

  defp shard(files) do
    with total when is_binary(total) <- System.get_env("TEST_TOTAL_SHARDS"),
         index when is_binary(index) <- System.get_env("TEST_SHARD_INDEX") do
      if status = System.get_env("TEST_SHARD_STATUS_FILE"), do: File.touch!(status)
      total = String.to_integer(total)
      index = String.to_integer(index)
      Enum.filter(files, &(:erlang.phash2(Path.basename(&1), total) == index))
    else
      _ -> files
    end
  end

  # --test_filter=<file>[:line] narrows to files; anything else is a tag filter.
  defp filter_files(files) do
    case System.get_env("TESTBRIDGE_TEST_ONLY") do
      nil ->
        files

      filter ->
        {path, _line} = split_line(filter)

        if String.ends_with?(path, ".exs") do
          Enum.filter(files, &String.ends_with?(&1, path))
        else
          files
        end
    end
  end

  defp tag_filters(args) do
    from_bridge =
      case System.get_env("TESTBRIDGE_TEST_ONLY") do
        nil ->
          []

        filter ->
          case split_line(filter) do
            {path, line} when line != nil ->
              if String.ends_with?(path, ".exs"), do: [only: [line: line]], else: []

            {other, nil} ->
              if String.ends_with?(other, ".exs") or not String.contains?(other, ":"),
                do: [],
                else: [only: [parse_tag(other)]]
          end
      end

    # `args` / `--test_arg`: mix test's tag switches, anywhere in the list.
    # Unknown switches are ignored rather than shifting the rest out of line.
    {parsed, _rest, _invalid} =
      OptionParser.parse(args, switches: [only: :keep, exclude: :keep, include: :keep])

    from_args =
      for {kind, tag} <- parsed, kind in [:only, :exclude, :include], do: {kind, [parse_tag(tag)]}

    filters = from_bridge ++ from_args

    case filters do
      [] ->
        []

      _ ->
        only = Keyword.get_values(filters, :only) |> List.flatten()
        include = Keyword.get_values(filters, :include) |> List.flatten()
        exclude = Keyword.get_values(filters, :exclude) |> List.flatten()
        # `--only x` is `--include x --exclude test`, as in mix test.
        [
          include: include ++ only,
          exclude: exclude ++ if(only != [], do: [:test], else: [])
        ]
    end
  end

  defp split_line(filter) do
    case Regex.run(~r/^(.*\.exs):(\d+)$/, filter) do
      [_, path, line] -> {path, line}
      _ -> {filter, nil}
    end
  end

  defp parse_tag(tag) do
    case String.split(tag, ":", parts: 2) do
      [k] -> String.to_atom(k)
      [k, v] -> {String.to_atom(k), v}
    end
  end
end

defmodule RulesElixir.JUnitFormatter do
  @moduledoc "ExUnit formatter writing JUnit XML to $XML_OUTPUT_FILE."
  use GenServer

  @impl true
  def init(_opts), do: {:ok, %{cases: %{}, start: System.monotonic_time(:millisecond)}}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{} = test}, state) do
    key = inspect(test.module)
    {:noreply, update_in(state.cases, &Map.update(&1, key, [test], fn tests -> [test | tests] end))}
  end

  def handle_cast({:suite_finished, _times}, state) do
    write(state)
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp write(state) do
    suites =
      for {name, tests} <- Enum.sort(state.cases) do
        tests = Enum.reverse(tests)
        failures = Enum.count(tests, &match?({:failed, _}, &1.state))
        skipped = Enum.count(tests, &match?({s, _} when s in [:skipped, :excluded], &1.state))
        time = Enum.sum(Enum.map(tests, & &1.time)) / 1_000_000

        cases =
          Enum.map(tests, fn t ->
            body =
              case t.state do
                {:failed, failures} ->
                  msg = ExUnit.Formatter.format_test_failure(t, failures, 1, 80, fn _, s -> s end)
                  ~s(<failure message="failed">#{escape(msg)}</failure>)

                {s, _} when s in [:skipped, :excluded] ->
                  "<skipped/>"

                _ ->
                  ""
              end

            ~s(<testcase classname="#{escape(name)}" name="#{escape(to_string(t.name))}" time="#{t.time / 1_000_000}">#{body}</testcase>)
          end)

        ~s(<testsuite name="#{escape(name)}" tests="#{length(tests)}" failures="#{failures}" skipped="#{skipped}" time="#{time}">) <>
          Enum.join(cases) <> "</testsuite>"
      end

    File.write!(
      System.fetch_env!("XML_OUTPUT_FILE"),
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n<testsuites>) <> Enum.join(suites) <> "</testsuites>\n"
    )
  end

  defp escape(s) do
    s
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
