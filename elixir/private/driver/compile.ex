defmodule RulesElixir.Compile do
  @moduledoc """
  Compiles one OTP application into `<out>/{ebin,priv,include}`.

  Order matches Mix's default compiler chain (yecc, leex, erlang, elixir, app):

    1. load compile-time config, load dep apps, push the project's mix.exs
    2. yecc/leex → generated .erl
    3. Erlang sources, ordered so parse transforms and behaviours a module
       needs are compiled (and loadable) before it
    4. Elixir sources via Kernel.ParallelCompiler
    5. beams made path-independent (RulesElixir.Reproducible), with a
       warning for any module whose code keeps a sandbox path
    6. the .app file — from .app.src (rebar3) or synthesised (Mix), with the
       compile_env reads Mix would record (RulesElixir.CompileEnv)

  priv/ and include/ are staged into the lib dir before any of it, and a
  first-party app's deps are checked against its mix.exs first
  (RulesElixir.DepsCheck).
  """

  import RulesElixir.Driver

  def run(spec) do
    app = String.to_atom(spec["app"])
    out = rooted(spec["out"])
    ebin = Path.join(out, "ebin")
    File.mkdir_p!(ebin)

    project_dir = rooted(spec["project_dir"]) || File.cwd!()
    elixir_srcs = rooted_all(spec["elixir_srcs"])
    erlang_srcs = rooted_all(spec["erlang_srcs"])
    leex_srcs = rooted_all(spec["leex_srcs"])
    yecc_srcs = rooted_all(spec["yecc_srcs"])
    include_dirs = rooted_all(spec["include_dirs"])
    mix_exs = rooted(spec["mix_exs"])
    app_src = rooted(spec["app_src"])
    build_path = rooted(spec["build_path"])
    config = spec["config"] && Map.update(spec["config"], "entry", nil, &rooted/1)
    # Beside the output, not in the temp dir: macOS's sandbox shares /tmp
    # between actions, and two of them may be compiling the same package (one
    # per hub or config). It is in the execroot, so Reproducible scrubs it too.
    gen_dir = out <> ".gen"

    for {k, v} <- spec["env_vars"] || %{}, do: System.put_env(k, v)
    # Variables naming a path (a precompiled NIF's cache): absolute, before
    # the cd below, which would leave an execroot-relative one dangling.
    for {k, v} <- spec["env_paths"] || %{}, do: System.put_env(k, rooted(v))

    ebins = add_code_paths(rooted_all(spec["code_paths"]))
    # The app's own ebin goes first: modules compiled earlier in this action
    # (parse transforms, behaviours, the Erlang half of a mixed project) must
    # be loadable by the ones compiled after them.
    :code.add_patha(String.to_charlist(ebin))

    # Everything from here on runs in the project root, as Mix does: mix.exs
    # itself often reads files relative to it (VERSION, src/*.app.src).
    File.cd!(project_dir)

    start_mix(spec["mix_env"] || "prod", mix_exs, build_path, spec["parent_env"])
    load_config(config)
    load_apps(ebins)

    # priv/ and include/ go in first: Mix symlinks priv before compiling, and
    # packages read their own priv at compile time via :code.priv_dir/1
    # (rustler's templates, phoenix_live_reload's JS, gettext catalogs).
    copy_tree(spec["priv"], Path.join(out, "priv"))
    copy_tree(spec["include_files"], Path.join(out, "include"))

    with :ok <- check_deps(spec, mix_exs),
         :ok <- yecc_leex(yecc_srcs, leex_srcs, gen_dir),
         generated = Path.wildcard(Path.join(gen_dir, "*.erl")),
         :ok <- RulesElixir.Erlang.compile(erlang_srcs ++ generated, ebin, include_dirs ++ [gen_dir], erlc_opts(spec)),
         :ok <- compile_elixir(elixir_srcs, ebin, spec) do
      if build_path, do: drop_symlinks(build_path)
      File.rm_rf!(gen_dir)
      RulesElixir.Reproducible.scrub_ebin(ebin)
      RulesElixir.AppFile.write(app, ebin, spec, app_src, RulesElixir.CompileEnv.collected())
    end
  end

  # First-party apps (strict_deps) must declare what their mix.exs declares
  # for this env — see RulesElixir.DepsCheck.
  defp check_deps(%{"strict_deps" => true} = spec, mix_exs) when is_binary(mix_exs) do
    RulesElixir.DepsCheck.check!(spec)
  end

  defp check_deps(_spec, _mix_exs), do: :ok

  # A declared output tree may not contain symlinks that leave it. Compile-time
  # tools link into the developer's checkout (LiveView links
  # phoenix-colocated/<app>/node_modules → assets/node_modules); under Bazel
  # the consumer of the build path supplies its own node_modules instead.
  defp drop_symlinks(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path)) do
      File.rm!(path)
    end

    :ok
  end

  # Mix (compile.erlang) appends :debug_info to the project's own options, so
  # a `debug_info: false` there still wins; rebar3 adds it unless erl_opts
  # say no_debug_info. Without it, :cover can't instrument the module.
  defp erlc_opts(spec) do
    opts = etf(spec["erlc_opts_etf"], [])
    if :no_debug_info in opts, do: List.delete(opts, :no_debug_info), else: opts ++ [:debug_info]
  end

  defp yecc_leex(yecc, leex, gen_dir) do
    # Empty, even where an unsandboxed run was interrupted before.
    File.rm_rf!(gen_dir)
    if yecc != [] or leex != [], do: File.mkdir_p!(gen_dir)

    results =
      Enum.map(yecc, fn src ->
        out = Path.join(gen_dir, Path.basename(src, ".yrl") <> ".erl")
        :yecc.file(String.to_charlist(src), parserfile: String.to_charlist(out), report: true)
      end) ++
        Enum.map(leex, fn src ->
          out = Path.join(gen_dir, Path.basename(src, ".xrl") <> ".erl")
          :leex.file(String.to_charlist(src), scannerfile: String.to_charlist(out), report: true)
        end)

    if Enum.all?(results, &match?({:ok, _}, &1)) or Enum.all?(results, &match?({:ok, _, _}, &1)) do
      :ok
    else
      {:error, "yecc/leex failed"}
    end
  end

  defp compile_elixir([], _ebin, _spec), do: :ok

  # Custom Mix compilers (`compilers: [:phoenix_live_view] ++ Mix.compilers()`)
  # speak a small protocol: Mix runs them in list order, and a compiler that
  # needs the Elixir compiler's result registers a callback with
  # Mix.Task.Compiler.after_compiler(:elixir, fun), which Mix pops and invokes
  # once compile.elixir returns. We run exactly that protocol — the compiler's
  # own code, not a re-implementation of it. Native-build compilers
  # (elixir_make, rustler) are never listed here: Bazel builds NIFs itself.
  defp compile_elixir(srcs, ebin, spec) do
    RulesElixir.CompileEnv.start()

    for compiler <- spec["mix_compilers"] || [] do
      Mix.Task.run("compile.#{compiler}", [])
    end

    result = compile_elixir_sources(srcs, ebin, spec)

    if spec["mix_compilers"] not in [nil, []] do
      status = if result == :ok, do: :ok, else: :error

      Mix.ProjectStack.pop_after_compiler(:elixir)
      |> Enum.reduce({status, []}, fn callback, acc -> callback.(acc) end)
    end

    result
  end

  defp compile_elixir_sources(srcs, ebin, spec) do
    opts = etf(spec["elixirc_opts_etf"], [])
    warnings_as_errors = spec["warnings_as_errors"] == true or Keyword.get(opts, :warnings_as_errors, false)

    # Like Mix, every compiler option the project sets in elixirc_options is
    # honoured — notably no_warn_undefined, which packages use for optional
    # deps (mint: `no_warn_undefined: [CAStore]`).
    Code.compiler_options(
      [
        docs: true,
        debug_info: true,
        ignore_module_conflict: false,
        no_warn_undefined: []
      ]
      |> Keyword.merge(Keyword.take(opts, Code.available_compiler_options() -- [:warnings_as_errors]))
      # Packages compile against a single OTP; prefer deterministic output.
      |> Keyword.put(:relative_paths, true)
    )

    case Kernel.ParallelCompiler.compile_to_path(srcs, ebin, return_diagnostics: true) do
      {:ok, _modules, %{compile_warnings: cw, runtime_warnings: rw}} ->
        if warnings_as_errors and (cw != [] or rw != []) do
          {:error, "#{length(cw) + length(rw)} warning(s) with warnings_as_errors"}
        else
          :ok
        end

      {:error, errors, _warnings} ->
        {:error, "Elixir compilation failed (#{length(errors)} error(s))"}
    end
  end

  # [[src, relative_dest], ...]
  defp copy_tree(nil, _dest), do: :ok

  defp copy_tree(pairs, dest) do
    for [src, rel] <- pairs do
      target = Path.join(dest, rel)
      src = rooted(src)

      if File.dir?(src) do
        # A directory (a tree artifact) is merged into `rel`. The sandbox
        # hands its files over as symlinks; copy what they point to.
        File.mkdir_p!(target)
        File.cp_r!(src, target, dereference_symlinks: true)
      else
        File.mkdir_p!(Path.dirname(target))
        File.cp!(src, target)
      end
    end

    :ok
  end
end
