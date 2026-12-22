# Inspects a fetched package and prints what its BUILD file needs, as JSON.
#
#   erl ... -s elixir start_cli -extra inspect.exs <package_dir> <out.json> <build_tools> <app>
#
# <build_tools> is the lock entry's, comma-separated; <app> is its name, for a
# rebar3 package that names itself nowhere else. Nothing here depends on where
# the package was fetched: the repository is cached for other workspaces.
#
# Runs inside a repository rule with the host BEAM toolchain. For Mix projects
# the package's own mix.exs is evaluated (Mix started, MIX_ENV=prod — deps are
# always evaluated in :prod, as `mix deps.compile` does) and its *data* read:
# elixirc_paths, erlc_paths, erlc_options, application/0, compilers. No Mix
# task runs. For rebar3 projects rebar.config (and rebar.config.script) is
# consulted the way rebar3 does.

[dir, out, tools, lock_app] = System.argv()
lock_tools = String.split(tools, ",", trim: true)

File.cd!(dir)

etf = fn term -> term |> :erlang.term_to_binary() |> Base.encode64() end

files_under = fn dirs, exts ->
  dirs
  |> Enum.flat_map(fn d -> Path.wildcard("#{d}/**/*.{#{Enum.join(exts, ",")}}") end)
  |> Enum.uniq()
  |> Enum.sort()
end

hex_meta =
  case :file.consult(~c"_rules_elixir/metadata.config") do
    {:ok, kv} -> Map.new(kv)
    _ -> %{}
  end

# A Hex lock entry lists the package's build tools; Mix prefers mix, then
# rebar3, then make — *among those listed* (telemetry ships a mix.exs but is
# published as rebar3-only, and Mix builds it with rebar3). Git deps have no
# list, so the files decide.
build_tool =
  cond do
    lock_tools != [] ->
      Enum.find(["mix", "rebar3", "make"], "none", &(&1 in lock_tools))

    File.regular?("mix.exs") -> "mix"
    File.regular?("rebar.config") or File.regular?("rebar.config.script") -> "rebar3"
    Path.wildcard("src/*.app.src") != [] -> "rebar3"
    File.regular?("Makefile") or File.regular?("erlang.mk") -> "make"
    true -> "none"
  end

info =
  case build_tool do
    "mix" ->
      Mix.start()
      Mix.env(:prod)
      Mix.target(:host)
      Mix.shell(Mix.Shell.Quiet)
      Code.compiler_options(ignore_module_conflict: true)
      Code.compile_file("mix.exs")
      config = Mix.Project.config()
      mod = Mix.Project.get!()

      application =
        if function_exported?(mod, :application, 0), do: mod.application(), else: []

      elixirc_paths = config[:elixirc_paths] || ["lib"]
      erlc_paths = config[:erlc_paths] || ["src"]
      include_path = config[:erlc_include_path] || "include"
      compilers = config[:compilers] || Mix.compilers()

      deps =
        for dep <- config[:deps] || [] do
          {name, opts} =
            case dep do
              {name, opts} when is_list(opts) -> {name, opts}
              {name, _req} -> {name, []}
              {name, _req, opts} -> {name, opts}
              name when is_atom(name) -> {name, []}
            end

          only = opts |> Keyword.get(:only, [:dev, :test, :prod]) |> List.wrap()

          %{
            "name" => Atom.to_string(Keyword.get(opts, :app, name) || name),
            "optional" => Keyword.get(opts, :optional, false),
            "runtime" => Keyword.get(opts, :runtime, true) != false,
            "prod" => :prod in only,
            "app" => Keyword.get(opts, :app, true) != false,
            "compile" => Keyword.get(opts, :compile, true) != false
          }
        end

      %{
        "build_tool" => "mix",
        "language" => to_string(config[:language] || :elixir),
        "app" => to_string(config[:app]),
        "version" => to_string(config[:version]),
        "elixir_srcs" => files_under.(elixirc_paths, ["ex"]),
        "erlang_srcs" => files_under.(erlc_paths, ["erl"]),
        "leex_srcs" => if(:leex in compilers, do: files_under.(erlc_paths, ["xrl"]), else: []),
        "yecc_srcs" => if(:yecc in compilers, do: files_under.(erlc_paths, ["yrl"]), else: []),
        "include_dirs" => [include_path],
        "erlc_opts_etf" => etf.(config[:erlc_options] || [:debug_info]),
        "elixirc_opts_etf" => etf.(config[:elixirc_options] || []),
        "app_spec_etf" => etf.(application),
        "compilers" => Enum.map(compilers, &to_string/1),
        "native" => Enum.any?(compilers, &(&1 in [:elixir_make, :rustler, :make])),
        "deps" => deps,
        "mix_exs" => "mix.exs",
        "app_src" => nil
      }

    "rebar3" ->
      config =
        case :file.consult(~c"rebar.config") do
          {:ok, terms} -> terms
          _ -> []
        end

      config =
        if File.regular?("rebar.config.script") do
          {:ok, result} =
            :file.script(~c"rebar.config.script", [
              {:CONFIG, config},
              {:SCRIPT, ~c"rebar.config.script"}
            ])

          result
        else
          config
        end

      src_dirs =
        case List.keyfind(config, :src_dirs, 0) do
          {:src_dirs, dirs} -> Enum.map(dirs, &to_string/1)
          _ -> ["src"]
        end

      erl_opts =
        case List.keyfind(config, :erl_opts, 0) do
          {:erl_opts, opts} -> opts
          _ -> []
        end

      # rebar3 always compiles with debug_info unless told no_debug_info.
      erl_opts =
        if :no_debug_info in erl_opts, do: erl_opts -- [:no_debug_info], else: Enum.uniq([:debug_info | erl_opts])

      app_src = Path.wildcard("{#{Enum.join(src_dirs, ",")}}/*.app.src") |> List.first()

      app =
        case app_src && :file.consult(String.to_charlist(app_src)) do
          {:ok, [{:application, app, _}]} -> Atom.to_string(app)
          _ -> to_string(hex_meta["app"] || lock_app)
        end

      native =
        Enum.any?(config, fn
          {:port_specs, _} -> true
          {:pre_hooks, hooks} -> Enum.any?(hooks, &match?({_, :compile, _}, &1))
          _ -> false
        end)

      %{
        "build_tool" => "rebar3",
        "language" => "erlang",
        "app" => app,
        "version" => to_string(hex_meta["version"] || "0.0.0"),
        "elixir_srcs" => [],
        "erlang_srcs" => files_under.(src_dirs, ["erl"]),
        "leex_srcs" => files_under.(src_dirs, ["xrl"]),
        "yecc_srcs" => files_under.(src_dirs, ["yrl"]),
        "include_dirs" => ["include"] ++ for({:i, d} <- erl_opts, do: to_string(d)),
        "erlc_opts_etf" => etf.(Enum.reject(erl_opts, &match?({:i, _}, &1))),
        "elixirc_opts_etf" => "",
        "app_spec_etf" => "",
        "compilers" => [],
        "native" => native,
        "deps" =>
          for dep <- (case List.keyfind(config, :deps, 0) do
                        {:deps, ds} -> ds
                        _ -> []
                      end) do
            name = if is_tuple(dep), do: elem(dep, 0), else: dep

            %{
              "name" => Atom.to_string(name),
              "optional" => false,
              "runtime" => true,
              "prod" => true,
              "app" => true,
              "compile" => true
            }
          end,
        "mix_exs" => nil,
        "app_src" => app_src
      }

    other ->
      %{"build_tool" => other, "app" => to_string(hex_meta["app"] || ""), "deps" => []}
  end

File.write!(out, JSON.encode!(info))
