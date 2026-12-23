"""erlang_app / elixir_app — compile one OTP application.

One action per application: the driver VM compiles yecc/leex, Erlang and
Elixir sources and writes the .app file, producing a lib dir tree artifact
(<app>/{ebin,priv,include}). Compiling per *application* rather than per module
is deliberate: Elixir's compiler resolves macros, structs and protocols across
the modules of an app in one pass (Kernel.ParallelCompiler), and splitting it
would mean re-expanding the same macros in every action.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load(":providers.bzl", "ElixirConfigInfo", "ErlangAppInfo", "PrecompiledNifInfo")
load(":toolchain.bzl", "BEAM_TOOLCHAIN_TYPE", "beam_base_args", "beam_inputs")

CONFIG_FLAG = str(Label("//elixir/settings:config"))
ENV_FLAG = str(Label("//elixir/settings:env"))
HUB_FLAG = str(Label("//elixir/settings:hub"))
ROOTED_FLAG = str(Label("//elixir/settings:rooted"))

ROOT_FLAGS = [CONFIG_FLAG, ENV_FLAG, HUB_FLAG, ROOTED_FLAG]

def root_settings(settings, attr, env = None):
    """The settings a root sets for everything under it.

    Its `config` and `hub`, where it has them, and the Mix env it compiles
    for. elixir_test, elixir_iex, elixir_format_test, elixir_format_fix and
    elixir_release are always the root of their graph; an app is when built
    on its own.
    """
    return {
        CONFIG_FLAG: attr.config if getattr(attr, "config", None) else settings[CONFIG_FLAG],
        ENV_FLAG: env if env else settings[ENV_FLAG],
        HUB_FLAG: attr.hub if getattr(attr, "hub", "") else settings[HUB_FLAG],
        ROOTED_FLAG: True,
    }

def app_settings(settings, attr):
    """An app's settings: its root's, or its own when it is the root.

    Mix applies only the root project's config and lock. A path dependency's
    config/ is never loaded, and its deps resolve against the root's mix.lock.
    So an app with `config` or `hub` under another root leaves that root's in
    place, and its whole subgraph with it: were it to set its own, every Hex
    package it shares with the root would compile twice, once per config or
    hub, and the root's code path would hold two applications of one name.
    """
    if settings[ROOTED_FLAG]:
        return {flag: settings[flag] for flag in ROOT_FLAGS}
    return root_settings(settings, attr)

def _app_transition_impl(settings, attr):
    return app_settings(settings, attr)

# An app built on its own is the *root*: its whole dependency graph compiles
# against its config and resolves path deps' Hex deps from its hub (see
# //elixir/settings). Under another root it takes that root's.
app_transition = transition(
    implementation = _app_transition_impl,
    inputs = ROOT_FLAGS,
    outputs = ROOT_FLAGS,
)

def package_dir(label):
    """The execroot-relative directory of a label's package."""
    parts = [p for p in [label.repo_root, label.package] if p]
    return "/".join(parts) if parts else "."

def package_short_dir(label):
    """The runfiles-relative directory of a label's package."""
    root = label.repo_root
    if root.startswith("external/"):
        root = "../" + root[len("external/"):]
    parts = [p for p in [root, label.package] if p]
    return "/".join(parts) if parts else "."

def _relative_to(f, label, subdir):
    """Path of `f` relative to `<package>/<subdir>/`, or None if outside it."""
    base = package_short_dir(label)
    short = f.short_path
    prefix = (base + "/" if base != "." else "") + subdir + "/"
    if short.startswith(prefix):
        return short[len(prefix):]
    return None

def _priv_pairs(ctx, nif):
    pairs = []
    for f in ctx.files.priv:
        rel = _relative_to(f, ctx.label, ctx.attr.priv_prefix)
        if rel == None:
            fail("{}: priv file {} is not under {}/".format(ctx.label, f.short_path, ctx.attr.priv_prefix), stack_trace = False)
        pairs.append([f.path, rel])
    for target, dest in ctx.attr.extra_priv.items():
        files = target.files.to_list()

        # A dest of "." or ending in "/" names a directory; otherwise a single
        # file is renamed to `dest`. A directory (nif_make's output, say) has
        # its contents merged into `dest`.
        as_dir = dest == "." or dest.endswith("/") or len(files) != 1
        for f in files:
            if f.is_directory:
                pairs.append([f.path, dest.rstrip("/") or "."])
            else:
                pairs.append([f.path, (dest.rstrip("/") + "/" + f.basename) if as_dir else dest])
    if nif:
        pairs.extend([[f.path, rel] for rel, f in sorted(nif.priv.items())])
    return pairs

def _include_pairs(ctx):
    pairs = []
    for f in ctx.files.include_files:
        rel = _relative_to(f, ctx.label, "include")
        pairs.append([f.path, rel if rel != None else f.basename])
    return pairs

def _beam_app_impl(ctx):
    tc = ctx.toolchains[BEAM_TOOLCHAIN_TYPE]
    app = ctx.attr.app_name or ctx.label.name
    env = ctx.attr._env[BuildSettingInfo].value
    mix_env = ctx.attr.dep_env or env
    config = ctx.attr._config[ElixirConfigInfo]

    lib_dir = ctx.actions.declare_directory("{}.beam/{}".format(ctx.label.name, app))

    deps = [d[ErlangAppInfo] for d in ctx.attr.deps]
    build_deps = [d[ErlangAppInfo] for d in ctx.attr.build_deps]
    compile_closure = depset(transitive = [d.transitive_lib_dirs for d in deps + build_deps])

    nif = ctx.attr.precompiled_nif[PrecompiledNifInfo] if ctx.attr.precompiled_nif else None
    compile_env = ctx.attr.compile_env | (nif.env if nif else {})

    project_dir = package_dir(ctx.label)
    spec = {
        "app": app,
        "version": ctx.attr.version,
        "language": ctx.attr.language,
        "project_dir": project_dir,
        "out": lib_dir.path,
        "code_paths": [d.path + "/ebin" for d in compile_closure.to_list()],
        "elixir_srcs": [f.path for f in ctx.files.srcs],
        "erlang_srcs": [f.path for f in ctx.files.erlang_srcs],
        "leex_srcs": [f.path for f in ctx.files.leex_srcs],
        "yecc_srcs": [f.path for f in ctx.files.yecc_srcs],
        "include_dirs": [project_dir + "/" + d for d in ctx.attr.include_dirs],
        "app_src": ctx.file.app_src.path if ctx.file.app_src else None,
        "mix_exs": ctx.file.mix_exs.path if ctx.file.mix_exs else None,
        # Mix.env() while it compiles; the config, and MIX_ENV, stay the
        # parent's (see dep_env).
        "mix_env": mix_env,
        "parent_env": env,
        "erlc_opts_etf": ctx.attr.erlc_opts_etf,
        "elixirc_opts_etf": ctx.attr.elixirc_opts_etf,
        "app_spec_etf": ctx.attr.app_spec_etf,
        "mod": ctx.attr.mod,
        "extra_applications": ctx.attr.extra_applications,
        "included_applications": ctx.attr.included_applications,
        "deps_apps": [d.app_name for d in deps],
        "build_deps_apps": [d.app_name for d in build_deps],
        "strict_deps": ctx.attr.strict_deps,
        "optional_deps_apps": ctx.attr.optional_apps,
        "priv": _priv_pairs(ctx, nif),
        "include_files": _include_pairs(ctx),
        "config": {"entry": config.entry.path, "env": env} if config.entry else None,
        "warnings_as_errors": ctx.attr.warnings_as_errors,
        "env_vars": compile_env,
        "mix_compilers": ctx.attr.mix_compilers,
    }
    if nif and nif.env_paths:
        # Execroot-relative paths, which the driver makes absolute: the
        # compile runs in the package's directory, which may be a symlink
        # into the repo contents cache, so `..` from it leads elsewhere.
        spec["env_paths"] = nif.env_paths

    outputs = [lib_dir]
    build_path = None
    if ctx.attr.capture_build_path:
        # Compile-time code that writes under Mix.Project.build_path() (e.g.
        # LiveView's colocated hooks → <build>/phoenix-colocated/<app>) gets a
        # declared output directory instead of a sandbox-discarded _build.
        build_path = ctx.actions.declare_directory(ctx.label.name + ".build")
        spec["build_path"] = build_path.path
        outputs.append(build_path)

    spec_file = ctx.actions.declare_file(ctx.label.name + ".compile.json")
    ctx.actions.write(spec_file, json.encode(spec), mnemonic = "ElixirSpec")

    args = ctx.actions.args()
    args.add_all(beam_base_args(tc))
    args.add_all(["-s", "elixir", "start_cli", "-extra", tc.driver_run.path, "compile", spec_file.path])

    direct_inputs = (
        ctx.files.srcs + ctx.files.erlang_srcs + ctx.files.leex_srcs + ctx.files.yecc_srcs +
        ctx.files.hdrs + ctx.files.data + ctx.files.priv + ctx.files.include_files + [spec_file] +
        [f for t in ctx.attr.extra_priv for f in t.files.to_list()] +
        ([ctx.file.app_src] if ctx.file.app_src else []) +
        ([ctx.file.mix_exs] if ctx.file.mix_exs else [])
    )

    # No resource_set: Bazel's default (1 CPU, 250 MB) fits. Measured over
    # 255 compiles in CI (2 schedulers each), CPU time / wall time was 0.91
    # overall and at most 0.94 for any app over 30 s. Ash's 678 files took
    # 113 s on one core's worth, held back by compile-time dependencies
    # between modules. Asking for more CPUs would only cut how many compiles
    # run at once. Peak memory had a median of 77-313 MB by app size and a
    # maximum of 526 MB, and idna's 9 files peaked at 461 MB, so file count
    # can't predict it either.
    ctx.actions.run(
        executable = tc.erl,
        arguments = [args],
        inputs = depset(direct_inputs, transitive = [compile_closure, config.files, beam_inputs(tc)] + ([nif.files] if nif else [])),
        outputs = outputs,
        env = tc.env | compile_env,
        mnemonic = "ElixirCompile" if ctx.attr.language == "elixir" else "ErlangCompile",
        progress_message = "Compiling %{label} (" + env + ")",
    )

    info = ErlangAppInfo(
        app_name = app,
        version = ctx.attr.version,
        lib_dir = lib_dir,
        transitive_lib_dirs = depset([lib_dir], transitive = [compile_closure]),
        runtime_apps = depset(
            [struct(app_name = app, version = ctx.attr.version, lib_dir = lib_dir)],
            transitive = [d.runtime_apps for d in deps],
        ),
    )
    groups = {"lib_dir": depset([lib_dir])}
    if build_path:
        groups["build_path"] = depset([build_path])
    return [
        DefaultInfo(files = depset([lib_dir])),
        OutputGroupInfo(**groups),
        info,
        # `bazel coverage`: the sources --instrumentation_filter may select
        # (elixir_test cover-compiles the matching modules at run time).
        coverage_common.instrumented_files_info(
            ctx,
            source_attributes = ["srcs", "erlang_srcs"],
            dependency_attributes = ["deps", "build_deps"],
            extensions = ["ex", "erl"],
            baseline_coverage_files = _baseline_coverage(ctx, tc, lib_dir, mix_env, env),
        ),
    ]

def _baseline_coverage(ctx, tc, lib_dir, mix_env, parent_env):
    """Every line this app's modules could run, at 0 calls, as LCOV.

    Bazel merges it into the combined coverage report, so an app no test
    touches shows at 0% rather than being left out. Without it Bazel lists
    the sources with no lines at all. Built only under `bazel coverage`, for
    apps --instrumentation_filter selects.
    """
    if not (ctx.configuration.coverage_enabled and ctx.coverage_instrumented()):
        return None
    out = ctx.actions.declare_file(ctx.label.name + ".baseline_lcov.dat")
    spec = ctx.actions.declare_file(ctx.label.name + ".baseline.json")
    ctx.actions.write(spec, mnemonic = "ElixirSpec", content = json.encode({
        "ebin": lib_dir.path + "/ebin",
        "sources": [f.path for f in ctx.files.srcs + ctx.files.erlang_srcs],
        "mix_exs": ctx.file.mix_exs.path if ctx.file.mix_exs else None,
        "mix_env": mix_env,
        "parent_env": parent_env,
        "out": out.path,
    }))
    args = ctx.actions.args()
    args.add_all(beam_base_args(tc))
    args.add_all(["-s", "elixir", "start_cli", "-extra", tc.driver_run.path, "baseline", spec.path])
    ctx.actions.run(
        executable = tc.erl,
        arguments = [args],
        inputs = depset([lib_dir, spec] + ([ctx.file.mix_exs] if ctx.file.mix_exs else []), transitive = [beam_inputs(tc)]),
        outputs = [out],
        env = tc.env,
        mnemonic = "ElixirBaselineCoverage",
        progress_message = "Listing the coverable lines of %{label}",
    )
    return [out]

_COMMON_ATTRS = {
    "app_name": attr.string(doc = "OTP application name (defaults to the target name)."),
    "version": attr.string(default = "0.0.0"),
    "srcs": attr.label_list(allow_files = [".ex"], doc = "Elixir sources (lib/**/*.ex)."),
    "erlang_srcs": attr.label_list(allow_files = [".erl"], doc = "Erlang sources (src/**/*.erl)."),
    "leex_srcs": attr.label_list(allow_files = [".xrl"]),
    "yecc_srcs": attr.label_list(allow_files = [".yrl"]),
    "hdrs": attr.label_list(allow_files = [".hrl"], doc = "Headers needed to compile (include/, src/)."),
    "include_dirs": attr.string_list(default = ["include"], doc = "-I dirs, relative to the package."),
    "include_files": attr.label_list(allow_files = True, doc = "Shipped in <lib>/include for dependents' include_lib."),
    "app_src": attr.label(allow_single_file = [".app.src", ".app"], doc = "rebar3-style src/<app>.app.src."),
    "mix_exs": attr.label(allow_single_file = ["mix.exs"], doc = "Pushed as the Mix project during compilation."),
    "data": attr.label_list(allow_files = True, doc = "Files read at compile time (README.md, VERSION, priv/gettext, ...)."),
    "priv": attr.label_list(allow_files = True, doc = "Files under <package>/priv, shipped in <lib>/priv."),
    "priv_prefix": attr.string(default = "priv"),
    "extra_priv": attr.label_keyed_string_dict(
        allow_files = True,
        doc = "Generated priv content (NIF .so, digested assets): label → path under priv/.",
    ),
    "precompiled_nif": attr.label(
        providers = [PrecompiledNifInfo],
        doc = "The package's precompiled NIF for the target platform (a nif_precompiled): its files join " +
              "priv/ and its environment the compile's. Generated Hex and git BUILD files select one per platform.",
    ),
    "deps": attr.label_list(providers = [ErlangAppInfo], doc = "Runtime dependencies (listed in the .app)."),
    "build_deps": attr.label_list(
        providers = [ErlangAppInfo],
        doc = "Compile-time only dependencies (Mix `runtime: false`): on the code path, not in the .app or a release.",
    ),
    "optional_apps": attr.string_list(doc = "Names of deps that are optional (listed under optional_applications)."),
    "app_spec_etf": attr.string(doc = "base64 ETF of the mix.exs application/0 keyword list."),
    "erlc_opts_etf": attr.string(doc = "base64 ETF of the erlc options (rebar.config erl_opts / mix erlc_options)."),
    "elixirc_opts_etf": attr.string(doc = "base64 ETF of mix.exs elixirc_options."),
    "mod": attr.string(doc = "Application callback module (Mix `mod:`)."),
    "extra_applications": attr.string_list(doc = "Mix `extra_applications:` (OTP apps like logger, crypto)."),
    "included_applications": attr.string_list(),
    "config": attr.label(
        providers = [ElixirConfigInfo],
        doc = "Compile-time config, for the whole graph when this app is the root (built on its own). " +
              "Under another root (a test, a release, an app using it as a path dep) that root's applies, as under Mix.",
    ),
    "hub": attr.string(
        doc = "The mix.lock hub that @elixir_deps labels resolve against when this app is the root. " +
              "Under another root that root's applies.",
    ),
    "warnings_as_errors": attr.bool(default = False),
    "strict_deps": attr.bool(
        default = True,
        doc = "Fail the compile when deps/build_deps disagree with mix_exs's deps for the current env " +
              "(see RulesElixir.DepsCheck). Generated Hex BUILD files set False.",
    ),
    "compile_env": attr.string_dict(doc = "Environment variables for the compile action."),
    "dep_env": attr.string(
        values = ["", "dev", "test", "prod"],
        doc = "For an app the project takes as a Mix dependency: what `Mix.env()` returns while it " +
              "compiles. Mix compiles every dependency (Hex, git, path, `in_umbrella`) in its `env:` " +
              "option, `:prod` by default, whatever the project's own env. Only an umbrella's own apps " +
              "share the project's. Config and the MIX_ENV variable stay the project's. Generated Hex " +
              "and git packages set \"prod\". Empty, the default, follows //elixir/settings:env. " +
              "It belongs to the target, not to an edge: leave it empty on a path library that is " +
              "also tested as a project of its own, as `mix test` in its directory would build it.",
    ),
    "mix_compilers": attr.string_list(
        doc = "Custom Mix compilers to run around compile.elixir (e.g. phoenix_live_view), " +
              "via Mix's own compiler protocol. Implies nothing about NIFs.",
    ),
    "capture_build_path": attr.bool(
        default = False,
        doc = "Declare Mix.Project.build_path() as an output (output group `build_path`).",
    ),
    "_config": attr.label(default = "//elixir/settings:config", providers = [ElixirConfigInfo]),
    "_env": attr.label(default = "//elixir/settings:env"),
}

def _make(language):
    return rule(
        implementation = _beam_app_impl,
        attrs = _COMMON_ATTRS | {
            "language": attr.string(default = language, values = ["elixir", "erlang"]),
        },
        cfg = app_transition,
        toolchains = [BEAM_TOOLCHAIN_TYPE],
        provides = [ErlangAppInfo],
    )

elixir_app = _make("elixir")
erlang_app = _make("erlang")
