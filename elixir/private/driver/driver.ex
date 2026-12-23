defmodule RulesElixir.Driver do
  @moduledoc """
  Dispatches a rules_elixir action.

  Every action hands the driver a JSON spec written by the Starlark rule.
  Paths in a spec are relative to the execroot; `rooted/1` makes them
  absolute up front, because compilation runs with the *project* directory as
  the working directory (exactly as Mix does — packages read README.md,
  priv/gettext, VERSION files... relative to their own root at compile time).
  """

  def main([command, spec_path | rest]) do
    init()
    spec = spec_path |> File.read!() |> JSON.decode!()

    result =
      case command do
        "compile" -> RulesElixir.Compile.run(spec)
        "consolidate" -> RulesElixir.Consolidate.run(spec)
        "test" -> RulesElixir.Test.run(spec, rest)
        "run" -> RulesElixir.Run.run(spec, rest)
        "format" -> RulesElixir.Format.run(spec)
        "format_fix" -> RulesElixir.Format.fix(spec)
        "lock" -> RulesElixir.Lock.run(spec)
        "release" -> RulesElixir.Release.run(spec)
        "digest" -> RulesElixir.Digest.run(spec)
        "eval" -> RulesElixir.Eval.run(spec, rest)
        "baseline" -> RulesElixir.Coverage.baseline(spec)
        other -> fail("unknown command #{inspect(other)}")
      end

    case result do
      :ok -> halt(0)
      {:error, code} when is_integer(code) -> halt(code)
      {:error, message} -> fail(message)
    end
  end

  def main(argv), do: fail("usage: run.exs <command> <spec.json>, got #{inspect(argv)}")

  @doc """
  Process-wide setup every entry point needs: remember the execroot (the
  working directory at startup), pin the toolchain's execroot-relative code
  path absolute (compilation chdirs into the project root), hand child
  processes the host's LD_LIBRARY_PATH back, and isolate Mix/Hex state.
  """
  def init do
    :persistent_term.put({__MODULE__, :execroot}, File.cwd!())
    :code.set_path(Enum.map(:code.get_path(), &:filename.absname/1))
    restore_ld_library_path()
    isolate_home()
  end

  # bin/erl put the toolchain's pinned OpenSSL on LD_LIBRARY_PATH for the VM
  # (ld.so has cached it by now, so the crypto NIF still finds it). Children —
  # cc for a NIF, a port program, a test's database — must see the host's
  # real value, not ours.
  defp restore_ld_library_path do
    case System.get_env("RULES_ELIXIR_ORIG_LD_LIBRARY_PATH") do
      nil -> :ok
      "" -> System.delete_env("LD_LIBRARY_PATH")
      orig -> System.put_env("LD_LIBRARY_PATH", orig)
    end

    System.delete_env("RULES_ELIXIR_ORIG_LD_LIBRARY_PATH")
  end

  # Mix and Hex look in ~/.mix, ~/.hex and ~/.mix/archives on start. An action
  # must never see the developer's archives or Hex cache, so every one of
  # those points at a fresh empty directory (Bazel's strict action env has no
  # HOME at all). Only Linux's sandbox discards the temp dir: elsewhere a killed
  # action's directory may still be there under our pid, and halt/1 removes ours.
  defp isolate_home do
    base =
      Path.join(
        System.get_env("TEST_TMPDIR") || System.tmp_dir!(),
        "rules_elixir_home_#{System.pid()}"
      )

    File.rm_rf!(base)
    :persistent_term.put({__MODULE__, :home}, base)

    for {var, dir} <- [
          {"HOME", "home"},
          {"MIX_HOME", "mix"},
          {"MIX_ARCHIVES", "mix/archives"},
          {"HEX_HOME", "hex"}
        ] do
      path = Path.join(base, dir)
      File.mkdir_p!(path)
      System.put_env(var, path)
    end

    System.put_env("HEX_OFFLINE", "1")
  end

  @spec fail(String.t()) :: no_return()
  def fail(message) do
    IO.puts(:stderr, "rules_elixir: " <> message)
    halt(1)
  end

  defp halt(code) do
    if home = :persistent_term.get({__MODULE__, :home}, nil), do: File.rm_rf(home)
    System.halt(code)
  end

  @doc "Decodes a base64 Erlang-term attribute (\"\" means `default`)."
  def etf(nil, default), do: default
  def etf("", default), do: default
  def etf(b64, _default), do: b64 |> Base.decode64!() |> :erlang.binary_to_term()

  @doc "The action's working directory at startup (the execroot / runfiles root)."
  def execroot, do: :persistent_term.get({__MODULE__, :execroot})

  @doc "Makes an execroot-relative path absolute (nil/\"\" pass through)."
  def rooted(nil), do: nil
  def rooted(""), do: nil
  def rooted(path), do: Path.expand(path, execroot())

  def rooted_all(nil), do: []
  def rooted_all(paths), do: Enum.map(paths, &rooted/1)

  @doc "Puts every dep's ebin on the code path (and its app spec in the VM)."
  def add_code_paths(ebins) do
    ebins = Enum.map(ebins, &String.to_charlist/1)
    :ok = :code.add_pathsa(ebins)
    ebins
  end

  @doc """
  Loads compile-time application config the way `mix loadconfig` does:
  evaluate config/config.exs (and whatever it imports) for the env/target,
  then put it in the application environment as *persistent*, so a later
  `Application.load/1` of the owning app does not overwrite it with the
  defaults from its .app file.
  """
  def load_config(nil), do: :ok

  def load_config(%{"entry" => nil}), do: :ok

  def load_config(%{"entry" => entry, "env" => env} = cfg) do
    target = Map.get(cfg, "target", "host")

    config =
      Config.Reader.read!(rooted(entry),
        env: String.to_atom(env),
        target: String.to_atom(target)
      )

    Application.put_all_env(config, persistent: true)
  end

  @doc """
  Loads config/runtime.exs over the compile-time config, as `mix app.config`
  (behind `mix test`, `mix run` and `iex -S mix`) does before starting apps.

  As in Mix (Mix.Tasks.Loadconfig.load_runtime/1), imports are disabled and
  the result is *deep merged* into each app's current env: a runtime.exs
  setting `config :shop, ShopWeb.Endpoint, http: [port: 4000]` adds to the
  endpoint's compile-time keyword list instead of replacing it.
  """
  def load_runtime_config(nil, _env), do: :ok

  def load_runtime_config(path, env) do
    runtime = Config.Reader.read!(path, env: String.to_atom(env), target: :host, imports: :disabled)

    merged =
      for {app, pairs} <- runtime do
        hd(Config.Reader.merge([{app, Application.get_all_env(app)}], [{app, pairs}]))
      end

    Application.put_all_env(merged, persistent: true)
  end

  @doc """
  What `mix app.start` does between loading config and starting apps
  (`Logger.App.stop/0`, which is `Application.stop(:logger)`). Logger has
  run since the VM booted, on its defaults: a `config :logger` loaded since
  changes nothing until it starts again. Stopped here, it starts again as a
  dependency of the apps started next and reads its config as it does: the
  level, `:default_handler` and `:default_formatter`. An app that doesn't
  depend on :logger leaves it stopped, as under Mix. Only call it before
  starting apps: under `--no-start` Mix leaves Logger as it booted.
  """
  def stop_logger do
    _ = Application.stop(:logger)
    :ok
  end

  @doc "Loads (without starting) every application whose .app is on the path."
  def load_apps(ebins) do
    for ebin <- ebins,
        app_file <- Path.wildcard(Path.join(to_string(ebin), "*.app")) do
      app = app_file |> Path.basename(".app") |> String.to_atom()

      case Application.load(app) do
        :ok -> :ok
        {:error, {:already_loaded, _}} -> :ok
        {:error, reason} -> IO.warn("could not load #{app}: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc """
  Mix's process-level state for code that asks Mix questions at compile time
  (Mix.env/0, Mix.target/0, Mix.Project.config/0, Mix.Project.build_path/0).
  When the package's own mix.exs is given it is evaluated and pushed, so
  `Mix.Project.config()` answers with the package's real configuration — the
  same context `mix deps.compile` would compile it in. No Mix *task* runs.

  `parent_env` is the env of the project being built, when `env` is a
  dependency's own: Mix compiles a dependency with `Mix.env()` set to its
  `env:` option (`:prod` by default) but leaves the OS's MIX_ENV alone, so
  the dependency sees the parent's there, as under `MIX_ENV=test mix test`.
  """
  def start_mix(env, mix_exs, build_path, parent_env \\ nil) do
    if build_path, do: System.put_env("MIX_BUILD_PATH", build_path)
    System.put_env("MIX_ENV", parent_env || env)
    System.put_env("MIX_TARGET", "host")
    Mix.start()
    Mix.env(String.to_atom(env))
    Mix.target(:host)
    # The VM runs -noinput, so a stray compile-time prompt fails fast rather
    # than blocking; info/error output still reaches the action log.
    Mix.shell(Mix.Shell.IO)

    if mix_exs && File.regular?(mix_exs) do
      Code.compiler_options(ignore_module_conflict: true)
      Code.compile_file(mix_exs)
      Code.compiler_options(ignore_module_conflict: false)
    end

    :ok
  end
end

defmodule RulesElixir.Eval do
  @moduledoc "Evaluates an expression with a set of apps on the code path (debug aid)."
  import RulesElixir.Driver

  def run(spec, _rest) do
    ebins = add_code_paths(rooted_all(spec["code_paths"]))
    load_apps(ebins)
    Code.eval_string(spec["expr"])
    :ok
  end
end
