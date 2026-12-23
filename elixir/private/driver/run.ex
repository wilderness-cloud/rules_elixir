defmodule RulesElixir.Run do
  @moduledoc """
  A VM prepared the way `mix run` prepares one, for `elixir_run_test`
  (`mix run [--no-start] -e '<expr>'` as a test) and `elixir_iex`
  (`iex -S mix` against the Bazel-built closure).

  `prepare/1`: the app and its closure on the code path (consolidated
  protocols first), the project's mix.exs pushed (so Mix.env/0, Mix.shell/0
  and Mix.raise/1 behave as under a Mix alias), compile-time config for the
  target's env, then config/runtime.exs when given (as `mix run` loads it),
  every application loaded — so `:application.get_key/2` and
  `Application.spec/2` answer — and the app started when asked. Starting it
  stops Logger first, as `mix app.start` does, so that Logger starts again
  as its dependency with `config :logger` applied. Without `start`, Logger
  keeps the defaults it booted with, as under `mix run --no-start`.
  """

  import RulesElixir.Driver

  def run(spec, _args) do
    prepare(spec)

    try do
      Code.eval_string(spec["expr"])
      :ok
    rescue
      error ->
        IO.puts(:stderr, Exception.format(:error, error, __STACKTRACE__))
        {:error, 1}
    catch
      kind, reason ->
        IO.puts(:stderr, Exception.format(kind, reason, __STACKTRACE__))
        {:error, 1}
    end
  end

  @doc "Prepares the VM (see the moduledoc); returns :ok."
  def prepare(spec) do
    for {k, v} <- spec["env_vars"] || %{}, do: System.put_env(k, v)
    if tmp = System.get_env("TEST_TMPDIR"), do: System.put_env("TMPDIR", tmp)

    ebins = add_code_paths(rooted_all(spec["code_paths"]))
    if consolidated = rooted(spec["consolidated"]), do: :code.add_patha(String.to_charlist(consolidated))

    env = spec["mix_env"] || "test"
    start_mix(env, rooted(spec["mix_exs"]), nil)
    load_config(spec["config"] && Map.update(spec["config"], "entry", nil, &rooted/1))
    load_runtime_config(rooted(spec["runtime_config"]), env)
    load_apps(ebins)
    File.cd!(rooted(spec["project_dir"]))

    if spec["start"] do
      app = String.to_atom(spec["app"])
      stop_logger()

      case Application.ensure_all_started(app) do
        {:ok, _} -> :ok
        {:error, reason} -> fail("could not start #{app}: #{inspect(reason)}")
      end
    end

    :ok
  end
end

defmodule RulesElixir.Shell do
  @moduledoc """
  `elixir_iex`'s entry point. The launcher starts the VM as `iex` does
  (`-user elixir` and `+iex`) and passes `-e 'RulesElixir.Shell.setup(spec)'`,
  which IEx evaluates before handing over the prompt — so the shell opens
  with the app's closure loaded, its config applied and (by default) the app
  started, like `iex -S mix`.
  """

  def setup(spec_path) do
    # Same process-wide setup the driver's main/1 does for every action.
    RulesElixir.Driver.init()
    spec = spec_path |> File.read!() |> JSON.decode!()
    RulesElixir.Run.prepare(spec)
    IO.puts("rules_elixir: #{spec["app"]} (MIX_ENV=#{spec["mix_env"]}) — the Bazel-built closure is loaded")
    :ok
  end
end
