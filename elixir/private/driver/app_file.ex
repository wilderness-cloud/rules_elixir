defmodule RulesElixir.AppFile do
  @moduledoc """
  Writes `ebin/<app>.app`.

  * rebar3-style packages ship `src/<app>.app.src`; we consult it, fill in
    `modules`, and resolve a non-literal `vsn` (git / {cmd, ...}) to the
    package version.
  * Mix-style projects get the file Mix.Tasks.Compile.App would write:
    applications = kernel, stdlib, (elixir), extra_applications, then every
    runtime dependency; optional deps are listed again under
    optional_applications so a release can boot without them.

  Either way the `compile_env` reads the Elixir compiler traced are recorded,
  as Mix records them: a release validates them at boot (Config.Provider) and
  refuses to start when runtime config contradicts a value a module was
  compiled with.
  """

  import RulesElixir.Driver, only: [etf: 2]

  def write(app, ebin, spec, app_src, compile_env \\ []) do
    modules =
      ebin
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> Enum.map(&(&1 |> Path.basename(".beam") |> String.to_atom()))
      |> Enum.sort()

    version = spec["version"] || "0.0.0"

    props =
      if app_src do
        from_app_src(app, app_src, modules, version, spec)
      else
        synthesise(app, modules, version, spec)
      end

    # Mix.Tasks.Compile.App: the key is present only when something was read.
    props =
      case compile_env do
        [] -> props
        env -> Keyword.put(props, :compile_env, env)
      end

    content = :io_lib.format(~c"~tp.~n", [{:application, app, props}])
    File.write!(Path.join(ebin, "#{app}.app"), content)
    :ok
  end

  defp from_app_src(app, app_src, modules, version, spec) do
    {:ok, [{:application, ^app, props}]} = :file.consult(String.to_charlist(app_src))

    vsn =
      case props[:vsn] do
        v when is_list(v) and v != [] -> if :io_lib.printable_list(v), do: v, else: ~c"#{version}"
        _ -> String.to_charlist(version)
      end

    applications = Keyword.get(props, :applications, [:kernel, :stdlib])
    # rebar3 also lets deps be implied; anything Bazel says is a runtime dep
    # but the .app.src forgot is appended (matches rebar3's behaviour for
    # deps listed in rebar.config but absent from applications).
    extra = Enum.map(spec["deps_apps"] || [], &String.to_atom/1) -- applications
    optional = Enum.map(spec["optional_deps_apps"] || [], &String.to_atom/1)

    props
    |> Keyword.put(:modules, modules)
    |> Keyword.put(:vsn, vsn)
    |> Keyword.put(:applications, applications ++ (extra -- optional))
    |> Keyword.put_new(:registered, [])
    |> Keyword.put_new(:description, String.to_charlist(Atom.to_string(app)))
  end

  # Hand-written BUILD files say mod = "Shop.Application" etc.; generated
  # ones carry the whole application/0 keyword list as ETF. Attributes win.
  defp app_spec(spec) do
    kw = etf(spec["app_spec_etf"], [])

    kw =
      case spec["mod"] do
        m when m in [nil, ""] -> kw
        m -> Keyword.put(kw, :mod, {Module.concat([m]), []})
      end

    Enum.reduce([:extra_applications, :included_applications], kw, fn key, kw ->
      case spec[Atom.to_string(key)] do
        list when is_list(list) and list != [] ->
          Keyword.put(kw, key, Enum.uniq(Keyword.get(kw, key, []) ++ Enum.map(list, &String.to_atom/1)))

        _ ->
          kw
      end
    end)
  end

  # Mirrors Mix.Tasks.Compile.App + Mix.Utils.project_apps/4: the dependency
  # half is Bazel's runtime deps (an explicit `applications:` replaces it), the
  # extra half may hold typed entries (`ssl: :optional`), and an app listed as
  # both required and optional is required.
  defp synthesise(app, modules, version, spec) do
    spec_kw = app_spec(spec)
    language = if spec["language"] == "erlang", do: [:kernel, :stdlib], else: [:kernel, :stdlib, :elixir]

    optional_deps = Enum.map(spec["optional_deps_apps"] || [], &String.to_atom/1)
    included = Keyword.get(spec_kw, :included_applications, [])

    dep_apps =
      for dep <- Enum.map(spec["deps_apps"] || [], &String.to_atom/1),
          dep not in included,
          do: {dep, if(dep in optional_deps, do: :optional, else: :required)}

    apps = Keyword.get(spec_kw, :applications) || dep_apps
    extra = Keyword.get(spec_kw, :extra_applications, [])
    {all, required, optional} = split_by_type(extra ++ apps)

    base = [
      description: spec_kw |> Keyword.get(:description, Atom.to_string(app)) |> to_charlist(),
      modules: modules,
      registered: Keyword.get(spec_kw, :registered, []),
      vsn: String.to_charlist(version),
      applications: Enum.uniq(language ++ Enum.reverse(all)),
      optional_applications: Enum.uniq(Enum.reverse(optional -- required))
    ]

    passthrough =
      for key <- [:mod, :env, :start_phases, :included_applications, :maxT, :maxP],
          Keyword.has_key?(spec_kw, key),
          do: {key, Keyword.fetch!(spec_kw, key)}

    base ++ passthrough
  end

  defp split_by_type(apps) do
    Enum.reduce(apps, {[], [], []}, fn
      app, {all, required, optional} when is_atom(app) -> {[app | all], [app | required], optional}
      {app, :required}, {all, required, optional} -> {[app | all], [app | required], optional}
      {app, :optional}, {all, required, optional} -> {[app | all], required, [app | optional]}
    end)
  end
end
