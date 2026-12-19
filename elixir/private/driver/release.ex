defmodule RulesElixir.Release do
  @moduledoc """
  Assembles an OTP release — the output `mix release` produces — without a Mix
  project build.

  `Mix.Tasks.Release` is two halves:

    * `Mix.Release.from_config!/3` resolves the application set. It calls
      `Mix.Project.deps_apps/0`, which converges Mix's dependency graph
      (deps/ on disk, the Hex SCM) — the machinery Bazel replaces. So the
      resolution below mirrors from_config! with Bazel's dependency set
      standing in for deps_apps; the result is the same `%Mix.Release{}`.
    * assembly (build_rel, copy erts/apps/consolidated, executables,
      overlays) — done here with Mix.Release's *public* functions
      (make_boot_script, make_sys_config, make_start_erl, copy_erts,
      copy_app, copy_ebin, rel_templates_path) and the very templates
      Mix.Tasks.Release embeds (Mix.Tasks.Release.Init.*_text), so the bin/
      script, env.sh, vm.args and overlay handling are Mix's own.

  The project's releases: config (mix.exs) is honoured: applications and
  their modes, include_erts, include_executables_for, overlays, steps
  (:assemble only), strip_beams, runtime_config_path, cookie.

  COOKIE: Mix writes a random one, which makes the artifact irreproducible.
  Unless the release config sets `cookie:`, it is derived from a hash of
  the release's own BEAM files — deterministic per build, and not
  guessable without the artifact (the same secrecy a random baked-in cookie
  has). RELEASE_COOKIE at runtime overrides it, as always.
  """

  import RulesElixir.Driver
  require EEx

  # Exactly what Mix.Tasks.Release embeds (embed_template/2).
  # (Mix's default vm.args template reads no assigns.)
  EEx.function_from_string(:defp, :vm_args_template, Mix.Tasks.Release.Init.vm_args_text(false), [:_assigns])
  EEx.function_from_string(:defp, :env_template, Mix.Tasks.Release.Init.env_text(), [:assigns])
  EEx.function_from_string(:defp, :cli_template, Mix.Tasks.Release.Init.cli_text(), [:assigns])

  @default_apps [kernel: :permanent, stdlib: :permanent, elixir: :permanent, sasl: :permanent]

  def run(spec) do
    out = rooted(spec["out"])
    consolidated = rooted(spec["consolidated"])
    add_code_paths(rooted_all(spec["code_paths"]))
    if consolidated, do: :code.add_patha(String.to_charlist(consolidated))

    File.cd!(rooted(spec["project_dir"]))
    start_mix("prod", rooted(spec["mix_exs"]), nil)
    {:ok, _} = Application.ensure_all_started(:crypto)
    Application.load(:sasl)

    config =
      if Mix.Project.get(), do: Mix.Project.config(), else: [app: String.to_atom(spec["app"])]

    config =
      config
      |> Keyword.put_new(:app, String.to_atom(spec["app"]))
      |> Keyword.put_new(:version, spec["version"])
      |> Keyword.put(:config_path, rooted(spec["config_path"]) || "config/config.exs")

    deps_apps = Enum.map(spec["deps_apps"] || [], &String.to_atom/1)
    name = if spec["name"] in [nil, ""], do: nil, else: String.to_atom(spec["name"])

    release = build(name, config, deps_apps, out, spec)
    release = assemble(release, config, consolidated, spec)
    copy_overlays(release, spec)
    copy_app_priv(release, config[:app], spec["app_priv"] || [])
    :ok
  end

  # Generated files (digested assets) into lib/<app>-<vsn>/priv of the root app.
  defp copy_app_priv(_release, _app, []), do: :ok

  defp copy_app_priv(release, app, pairs) do
    vsn = release.applications |> Map.fetch!(app) |> Keyword.fetch!(:vsn)
    priv = Path.join([release.path, "lib", "#{app}-#{vsn}", "priv"])

    for [src, rel] <- pairs do
      target = Path.join(priv, rel)
      src = rooted(src)

      if File.dir?(src) do
        # A directory artifact (digested static/): merge its contents in.
        File.mkdir_p!(target)
        File.cp_r!(src, target)
      else
        File.mkdir_p!(Path.dirname(target))
        File.cp!(src, target)
      end
    end

    :ok
  end

  ## Resolution (mirrors Mix.Release.from_config!/3)

  defp build(name, config, deps_apps, out, spec) do
    {name, apps, opts} = find_release(name, config)

    opts =
      [overwrite: true, quiet: true, strip_beams: true]
      |> Keyword.merge(opts)
      |> Keyword.put(:path, out)

    {include_erts, opts} = Keyword.pop(opts, :include_erts, true)
    {erts_source, erts_lib_dir, erts_version} = include_erts |> target_erts(spec) |> erts_data()

    loaded = load_apps(apps, deps_apps, %{}, erts_lib_dir, [], apps)

    {loaded, apps} =
      if Map.has_key?(loaded, :iex) do
        {loaded, apps}
      else
        {load_apps([iex: :none], deps_apps, loaded, erts_lib_dir, [], apps), apps ++ [iex: :none]}
      end

    start_boot = build_start_boot(loaded, apps)
    {path, opts} = Keyword.pop(opts, :path)
    {version, opts} = Keyword.pop(opts, :version, spec["version"] || config[:version])

    version =
      case version do
        {:from_app, app} -> to_string(Application.spec(app, :vsn))
        v -> to_string(v)
      end

    {config_providers, opts} = Keyword.pop(opts, :config_providers, [])
    {_steps, opts} = Keyword.pop(opts, :steps, [:assemble])

    %Mix.Release{
      name: name,
      version: version,
      path: path,
      version_path: Path.join([path, "releases", version]),
      erts_source: erts_source,
      erts_version: erts_version,
      applications: Map.delete(loaded, :erts),
      boot_scripts: %{start: start_boot, start_clean: build_start_clean_boot(start_boot)},
      config_providers: config_providers,
      options: opts,
      overlays: [],
      steps: []
    }
  end

  defp find_release(name, config) do
    releases = Keyword.get(config, :releases, [])

    {name, opts} =
      cond do
        name && releases[name] -> {name, releases[name]}
        name -> {name, []}
        match?([{_, _}], releases) -> hd(releases)
        default = config[:default_release] -> {default, releases[default] || []}
        true -> {Keyword.fetch!(config, :app), []}
      end

    opts = if is_function(opts, 0), do: opts.(), else: opts
    {apps, opts} = Keyword.pop(opts, :applications, [])
    app = Keyword.fetch!(config, :app)
    apps = Keyword.merge(@default_apps, apps)

    if Keyword.has_key?(apps, app),
      do: {name, apps, opts},
      else: {name, apps ++ [{app, :permanent}], opts}
  end

  # `include_erts: true` means "the ERTS of the platform the release runs on".
  # Under Bazel that is the runtime toolchain's OTP (target platform), not the
  # VM running this action (exec platform) — erts_data/1 on a path then also
  # resolves OTP's own applications (crypto, asn1, ...) from that OTP's lib/.
  defp target_erts(true, %{"target_otp_root" => root}) when is_binary(root) do
    case Path.wildcard(Path.join(rooted(root), "erts-*")) do
      [erts] -> erts
      other -> fail("expected one erts-* in the target OTP at #{root}, found #{inspect(other)}")
    end
  end

  defp target_erts(include_erts, _spec), do: include_erts

  defp erts_data(false), do: {nil, :code.lib_dir(), :erlang.system_info(:version)}

  defp erts_data(true) do
    version = :erlang.system_info(:version)
    {:filename.join(:code.root_dir(), ~c"erts-#{version}"), :code.lib_dir(), version}
  end

  defp erts_data(source) when is_binary(source) do
    [_, vsn] = source |> Path.basename() |> String.split("-")
    lib = source |> Path.dirname() |> Path.join("lib") |> to_charlist()
    {to_charlist(source), lib, to_charlist(vsn)}
  end

  defp load_apps(apps, deps_apps, seen, otp_root, optional, overrides) do
    for {app, mode} <- apps, reduce: seen do
      seen ->
        properties = seen[app]

        cond do
          is_nil(properties) ->
            load_app(app, overrides[app] || mode, deps_apps, seen, otp_root, optional, overrides)

          Keyword.has_key?(overrides, app) ->
            seen

          new_mode = merge_mode!(app, mode, properties[:mode]) ->
            children = properties |> Keyword.get(:applications, []) |> Enum.map(&{&1, new_mode})
            seen = put_in(seen[app][:mode], new_mode)
            load_apps(children, deps_apps, seen, otp_root, Keyword.get(properties, :optional_applications, []), overrides)

          true ->
            seen
        end
    end
  end

  defp merge_mode!(_app, mode, mode), do: nil

  defp merge_mode!(app, left, right) do
    if left == :included or right == :included do
      fail("#{inspect(app)} is listed both as a regular application and as an included application")
    else
      Enum.find([:permanent, :transient, :temporary, :load, :none], &(&1 in [left, right]))
    end
  end

  defp load_app(app, mode, deps_apps, seen, otp_root, optional, overrides) do
    cond do
      path = app not in deps_apps && otp_path(otp_root, app) ->
        do_load_app(app, mode, path, deps_apps, seen, otp_root, true, overrides)

      path = code_path(app) ->
        do_load_app(app, mode, path, deps_apps, seen, otp_root, false, overrides)

      app in optional ->
        seen

      true ->
        fail("could not find application #{inspect(app)} for the release (missing from deps?)")
    end
  end

  defp otp_path(otp_root, app) do
    case Path.wildcard(Path.join(otp_root, "#{app}-*")) do
      [] -> nil
      paths -> paths |> Enum.sort() |> List.last() |> to_charlist()
    end
  end

  defp code_path(app) do
    case :code.lib_dir(app) do
      {:error, :bad_name} -> nil
      path -> path
    end
  end

  defp do_load_app(app, mode, path, deps_apps, seen, otp_root, otp_app?, overrides) do
    {:ok, [{:application, ^app, properties}]} = :file.consult(Path.join(path, "ebin/#{app}.app"))
    seen = Map.put(seen, app, [path: path, otp_app?: otp_app?, mode: mode] ++ properties)
    child_mode = if mode == :included, do: :load, else: mode
    children = properties |> Keyword.get(:applications, []) |> Enum.map(&{&1, child_mode})
    optional = Keyword.get(properties, :optional_applications, [])
    seen = load_apps(children, deps_apps, seen, otp_root, optional, overrides)
    included = properties |> Keyword.get(:included_applications, []) |> Enum.map(&{&1, :included})
    load_apps(included, deps_apps, seen, otp_root, [], overrides)
  end

  defp build_start_boot(all, specified) do
    specified ++
      Enum.sort(
        for {app, props} <- all,
            not List.keymember?(specified, app, 0),
            do: {app, if(props[:mode] == :included, do: :load, else: props[:mode])}
      )
  end

  defp build_start_clean_boot(boot) do
    for({app, mode} <- boot, do: {app, if(mode == :none, do: :none, else: :load)})
    |> Keyword.put(:stdlib, :permanent)
    |> Keyword.put(:kernel, :permanent)
  end

  ## Assembly (mirrors Mix.Tasks.Release.assemble/1)

  defp assemble(release, config, consolidated, spec) do
    File.rm_rf!(release.path)
    version_path = release.version_path
    File.mkdir_p!(version_path)
    release = add_runtime_config(release, config, version_path, spec)

    sys_config =
      if File.regular?(config[:config_path]),
        do: Config.Reader.read!(config[:config_path], env: :prod, target: :host),
        else: []

    release = put_in(release.options[:cookie], release.options[:cookie] || derived_cookie(release))
    prepend = if consolidated, do: ["$RELEASE_LIB/../releases/#{release.version}/consolidated"], else: []

    for {boot_name, modes} <- release.boot_scripts do
      sys_path = Path.join(version_path, Atom.to_string(boot_name))
      ok!(Mix.Release.make_boot_script(release, sys_path, modes, prepend))

      if boot_name == :start,
        do: File.rename!(sys_path <> ".rel", Path.join(version_path, "#{release.name}.rel")),
        else: File.rm(sys_path <> ".rel")
    end

    for file <- ["vm.args", "remote.vm.args"], do: write_template(release, file, &vm_args_template/1, Path.join(version_path, file))
    ok!(Mix.Release.make_sys_config(release, sys_config, {:system, "RELEASE_SYS_CONFIG", ".config"}))
    ok!(Mix.Release.make_cookie(release, Path.join(release.path, "releases/COOKIE")))
    ok!(Mix.Release.make_start_erl(release, Path.join(release.path, "releases/start_erl.data")))

    _ = Mix.Release.copy_erts(release)
    for app <- Map.keys(release.applications), do: Mix.Release.copy_app(release, app)

    if consolidated do
      Mix.Release.copy_ebin(release, consolidated, Path.join(version_path, "consolidated"))
    end

    executables(release)
    release
  end

  defp ok!(:ok), do: :ok
  defp ok!({:error, message}), do: fail(to_string(message))

  defp add_runtime_config(%{options: opts} = release, config, version_path, spec) do
    default = rooted(spec["runtime_config"]) || Path.join(Path.dirname(config[:config_path]), "runtime.exs")

    path =
      cond do
        opts[:runtime_config_path] == false -> nil
        p = opts[:runtime_config_path] -> p
        File.exists?(default) -> default
        true -> nil
      end

    if path do
      File.cp!(path, Path.join(version_path, "runtime.exs"))
      init = {:system, "RELEASE_ROOT", "/releases/#{release.version}/runtime.exs"}
      provider = {Config.Reader, [path: init, env: :prod, target: :host, imports: :disabled]}
      release = update_in(release.config_providers, &[provider | &1])
      update_in(release.options, &Keyword.put_new(&1, :reboot_system_after_config, false))
    else
      release
    end
  end

  defp derived_cookie(release) do
    digest =
      release.applications
      |> Enum.sort()
      |> Enum.flat_map(fn {_app, props} ->
        if props[:otp_app?], do: [], else: Path.wildcard(Path.join(to_string(props[:path]), "ebin/*.beam"))
      end)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, File.read!(&1)))
      |> :crypto.hash_update("#{release.name}-#{release.version}")
      |> :crypto.hash_final()

    Base.encode32(digest, padding: false)
  end

  defp executables(release) do
    bin = Path.join(release.path, "bin")
    File.mkdir_p!(bin)
    elixir_bin = Application.app_dir(:elixir, "../../bin")

    for os <- Keyword.get(release.options, :include_executables_for, [:unix]), os == :unix do
      write_template(release, "env.sh", &env_template/1, Path.join(release.version_path, "env.sh"))
      cli = Path.join(bin, "#{release.name}")
      File.write!(cli, cli_template(release: release))
      File.chmod!(cli, 0o755)

      for {file, fun} <- [{"elixir", &elixir_script(&1, release)}, {"iex", &File.read!/1}] do
        source = Path.join(elixir_bin, file)

        if File.regular?(source) do
          target = Path.join(release.version_path, file)
          File.write!(target, fun.(source))
          File.chmod!(target, 0o755)
        end
      end
    end

    :ok
  end

  defp elixir_script(source, release) do
    contents =
      source
      |> File.read!()
      |> String.replace(~s[ -elixir_root "$SCRIPT_PATH"/../lib -pa "$SCRIPT_PATH"/../lib/elixir/ebin ], " ")

    if release.erts_source do
      String.replace(contents, ~s[ERTS_BIN="$ERTS_BIN"], ~s[ERTS_BIN="$SCRIPT_PATH"/../../erts-#{release.erts_version}/bin/])
    else
      contents
    end
  end

  # rel/<file>.eex in the project wins over Mix's default, as in mix release.
  defp write_template(release, file, default_fun, target) do
    custom = Mix.Release.rel_templates_path(release, file <> ".eex")

    content =
      if File.exists?(custom),
        do: EEx.eval_file(custom, assigns: [release: release]),
        else: default_fun.(release: release)

    File.write!(target, content)
  end

  defp copy_overlays(release, _spec) do
    default = Mix.Release.rel_templates_path(release, "overlays")
    overlays = if File.dir?(default), do: [default | List.wrap(release.options[:overlays])], else: List.wrap(release.options[:overlays])
    for dir <- overlays, do: File.cp_r!(dir, release.path)
    :ok
  end

  # Used by the env/cli templates.
  defp release_mode(release, env_var) do
    reboot? = Keyword.get(release.options, :reboot_system_after_config, false)

    if reboot? and release.config_providers != [],
      do: "-elixir config_provider_reboot_mode #{env_var}",
      else: "-mode #{env_var}"
  end
end
