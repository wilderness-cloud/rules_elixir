"""elixir_test — ExUnit as a Bazel test; elixir_run_test — `mix run -e` as one.

    elixir_test(
        name = "test",
        app = ":shop",                      # compiled in the test env
        config = ":config",
        srcs = glob(["test/**/*_test.exs"]),
        test_helper = "test/test_helper.exs",
        data = glob(["test/features/**"]),
        services = [":cockroach", ":valkey"],
        ecto_repos = ["Shop.Repo"],
    )

The test target transitions its graph to env "test" (and the app's config),
so `app` is compiled with test-only deps and elixirc_paths(:test) via
`select(@wilderness_rules_elixir//elixir/settings:test)` — the same app target serves
build, test and release. Protocols are consolidated over the test closure
(what `mix test` does), services are started per test run, Ecto repos are
created and migrated before the app boots (the `ecto.create`/`ecto.migrate`
half of the conventional `test` alias), and results are reported as JUnit XML.
As `mix app.start` does, Logger is stopped before the repos and the app start,
and starts again as their dependency, so `config :logger` (the level,
`:default_handler`, `:default_formatter`) applies. Under `no_start` it keeps
the defaults the VM booted it with, as under `mix test --no-start`.

`bazel coverage` works like `mix test --cover`: the modules of every app the
--instrumentation_filter selects are cover-compiled from their debug info
before the app starts, mix.exs `test_coverage: [ignore_modules: ...]` is
honoured, and line counts are written as LCOV for Bazel's merger (one
combined LCOV report, Bazel's default since 9.0).

    elixir_run_test(
        name = "boundaries",
        app = ":api",
        expr = "Shop.Boundaries.check!()",
    )

runs an expression with the app loaded but not started — the test-world
equivalent of a `mix run --no-start -e '...'` alias in `mix precommit` —
and fails if it raises.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load(":beam_app.bzl", "ROOT_FLAGS", "package_short_dir", "root_settings")
load(":env.bzl", "env_value")
load(":providers.bzl", "ElixirConfigInfo", "ErlangAppInfo")
load(":service.bzl", "TestServiceInfo", "services_script")
load(":toolchain.bzl", "BEAM_TOOLCHAIN_TYPE", "beam_base_args", "beam_inputs", "beam_runfiles_args", "runfiles_path")

def _test_transition_impl(settings, attr):
    return root_settings(settings, attr, env = getattr(attr, "mix_env", "") or "test")

test_transition = transition(
    implementation = _test_transition_impl,
    inputs = ROOT_FLAGS,
    outputs = ROOT_FLAGS,
)

def consolidate_protocols(ctx, tc, lib_dirs, name):
    """Declares the protocol consolidation action over `lib_dirs`."""
    out = ctx.actions.declare_directory(name)
    spec = ctx.actions.declare_file(name + ".json")
    ctx.actions.write(spec, mnemonic = "ElixirSpec", content = json.encode({
        "out": out.path,
        "code_paths": [d.path + "/ebin" for d in lib_dirs.to_list()],
    }))
    args = ctx.actions.args()
    args.add_all(beam_base_args(tc))
    args.add_all(["-s", "elixir", "start_cli", "-extra", tc.driver_run.path, "consolidate", spec.path])
    ctx.actions.run(
        executable = tc.erl,
        arguments = [args],
        inputs = depset([spec], transitive = [lib_dirs, beam_inputs(tc)]),
        outputs = [out],
        env = tc.env,
        mnemonic = "ElixirConsolidate",
        progress_message = "Consolidating protocols for %{label}",
    )
    return out

def _coverage_ebins(ctx, lib_dirs):
    """Ebins of the apps whose sources --instrumentation_filter selected."""
    if not ctx.configuration.coverage_enabled:
        return []
    instrumented = depset(transitive = [
        t[InstrumentedFilesInfo].instrumented_files
        for t in [ctx.attr.app] + ctx.attr.deps
        if InstrumentedFilesInfo in t
    ])
    packages = {(f.owner.repo_name, f.owner.package): True for f in instrumented.to_list()}
    return [
        d.short_path + "/ebin"
        for d in lib_dirs.to_list()
        if (d.owner.repo_name, d.owner.package) in packages
    ]

def _closure(ctx):
    """Lib dirs of the app under test, its deps, and the extra test deps."""
    return depset(transitive = [ctx.attr.app[ErlangAppInfo].transitive_lib_dirs] + [
        d[ErlangAppInfo].transitive_lib_dirs
        for d in ctx.attr.deps
    ])

def _location_targets(ctx):
    """The targets `env` may name in a location function.

    As for a native test's: its data, srcs and deps, and here its app too.
    """
    targets = {}
    for name in ["data", "srcs", "deps"]:
        for t in getattr(ctx.attr, name, []):
            targets[t.label] = t
    app = getattr(ctx.attr, "app", None)
    if app:
        targets[app.label] = app
    return targets.values()

def _write_launcher(ctx, tc, command, spec_file, services = [], interactive = False):
    """The executable every BEAM test (and `bazel run` target) runs.

    It runs from the main repository's runfiles directory, exports the BEAM
    environment and the target's `env` (location functions as absolute
    runfiles paths, the rest shell-expanded; see env.bzl), starts `services`,
    and execs the toolchain's erl — on the driver (`command`), or, when
    `interactive`, as `iex` does (`-user elixir +iex`, stdin kept) with the
    driver's RulesElixir.Shell.setup/1 evaluated before the prompt.
    """

    # Not named after the target: `elixir_test(name = "test")` in a Mix
    # project would put a file at <pkg>/test in runfiles, shadowing the test/
    # directory the suite reads from.
    launcher = ctx.actions.declare_file(ctx.label.name + "." + command + ".sh")
    if interactive:
        # -noinput would leave IEx without a terminal.
        args = [a for a in beam_runfiles_args(tc) if a != "-noinput"]

        # Foreground, not exec: a services trap (if any) must still fire on exit.
        run = "\"$_runfiles_main/{erl}\" {args} -user elixir -extra --no-halt +iex -e 'RulesElixir.Shell.setup(\"{spec}\")' \"$@\"".format(
            erl = runfiles_path(tc.erl.path),
            args = " ".join(["'{}'".format(a) for a in args]),
            spec = spec_file.short_path,
        )
    else:
        run = "set +e\n\"$_runfiles_main/{erl}\" {args} -s elixir start_cli -extra '{driver}' {command} '{spec}' \"$@\"\n_status=$?\nexit $_status".format(
            erl = runfiles_path(tc.erl.path),
            args = " ".join(["'{}'".format(a) for a in beam_runfiles_args(tc)]),
            driver = tc.driver_run.short_path,
            command = command,
            spec = spec_file.short_path,
        )

    env = getattr(ctx.attr, "env", {})
    targets = _location_targets(ctx) if env else []
    expand = lambda s: ctx.expand_location(s, targets = targets)
    ctx.actions.write(launcher, mnemonic = "ElixirLauncher", content = """#!/usr/bin/env bash
# Generated by rules_elixir ({kind} {label}).
set -euo pipefail
_runfiles_main="$PWD"
_runfiles_root="${{_runfiles_main%/*}}"
{beam_env}
{user_env}
{services}
{run}
""".format(
        kind = ctx.attr._kind,
        label = str(ctx.label),
        beam_env = "\n".join(["export {}='{}'".format(k, v) for k, v in tc.env.items()]),
        # Double-quoted: `env` values may reference ${TEST_TMPDIR} and friends.
        user_env = "\n".join(["export {}=\"{}\"".format(k, env_value(v, expand)) for k, v in env.items()]),
        services = services_script(services),
        run = run,
    ), is_executable = True)
    return launcher

# Bazel 9 runs a test action in the rule's "test" exec group: on the first
# exec platform that matches the target platform (Bazel's default test
# toolchain type), where there is one. The OTP the test runs on has to come
# from that group too. From the rule's default group it would be the OTP of
# the platform builds run on, a Mac's under Linux remote execution, say.
# Declaring the group replaces Bazel's, so it keeps Bazel's toolchain type,
# optional as there: a test still builds for a platform nothing can run.
TEST_EXEC_GROUPS = {
    "test": exec_group(toolchains = [
        BEAM_TOOLCHAIN_TYPE,
        config_common.toolchain_type("@bazel_tools//tools/test:default_test_toolchain_type", mandatory = False),
    ]),
}

def _test_toolchain(ctx):
    """The BEAM toolchain of the platform a test runs on (see TEST_EXEC_GROUPS)."""
    return ctx.exec_groups["test"].toolchains[BEAM_TOOLCHAIN_TYPE]

def _beam_test(ctx, command, lib_dirs, spec, interactive = False):
    """The common half of a BEAM test: consolidation, spec, launcher, runfiles.

    Protocol consolidation is a build action, so it uses the default exec
    group's toolchain. The launcher and runfiles use the OTP the target runs
    on: the "test" group's for a test, the default group's for `bazel run`
    (`interactive`, elixir_iex, which isn't a test and runs on the host).

    Returns:
        DefaultInfo
    """
    tc = ctx.toolchains[BEAM_TOOLCHAIN_TYPE]
    run_tc = tc if interactive else _test_toolchain(ctx)
    app = ctx.attr.app[ErlangAppInfo]
    config = ctx.attr._config[ElixirConfigInfo]
    env = ctx.attr._env[BuildSettingInfo].value

    consolidated = consolidate_protocols(ctx, tc, lib_dirs, ctx.label.name + ".consolidated")

    spec = spec | {
        "app": app.app_name,
        "mix_env": env,
        "project_dir": ctx.attr.project_dir or package_short_dir(ctx.attr.app.label),
        "consolidated": consolidated.short_path,
        "code_paths": [d.short_path + "/ebin" for d in lib_dirs.to_list()],
        "config": {"entry": config.entry.short_path, "env": env} if config.entry else None,
        # `mix test`, `mix run` and `iex -S mix` all load config/runtime.exs
        # (mix app.config) after the compile-time config.
        "runtime_config": config.runtime.short_path if config.runtime else None,
        "mix_exs": ctx.file.mix_exs.short_path if ctx.file.mix_exs else None,
        # Not `env`: the launcher exports it, expanded (absolute runfiles
        # paths, ${TEST_TMPDIR}...), and the driver would put the raw
        # values back over it.
    }
    spec_file = ctx.actions.declare_file(ctx.label.name + "." + command + ".json")
    ctx.actions.write(spec_file, json.encode(spec), mnemonic = "ElixirSpec")

    services = [s[TestServiceInfo] for s in getattr(ctx.attr, "services", [])]
    launcher = _write_launcher(ctx, run_tc, command, spec_file, services, interactive)

    runfiles = ctx.runfiles(
        files = getattr(ctx.files, "srcs", []) + ctx.files.data + [spec_file, consolidated] +
                ([ctx.file.test_helper] if getattr(ctx.file, "test_helper", None) else []) +
                ([ctx.file.mix_exs] if ctx.file.mix_exs else []) +
                ([config.runtime] if config.runtime else []),
        transitive_files = depset(transitive = [lib_dirs, config.files, beam_inputs(run_tc)]),
    )
    for s in services:
        runfiles = runfiles.merge(s.runfiles)
    for d in ctx.attr.data:
        runfiles = runfiles.merge(d[DefaultInfo].default_runfiles)

    return DefaultInfo(executable = launcher, runfiles = runfiles)

def _elixir_test_impl(ctx):
    lib_dirs = _closure(ctx)
    default = _beam_test(ctx, "test", lib_dirs, {
        "test_files": [f.short_path for f in ctx.files.srcs],
        "test_helper": ctx.file.test_helper.short_path if ctx.file.test_helper else None,
        "no_start": ctx.attr.no_start,
        "ecto_repos": ctx.attr.ecto_repos,
        "allow_empty": ctx.attr.allow_empty,
        "coverage_ebins": _coverage_ebins(ctx, lib_dirs),
    })
    return [
        default,
        # Lets Bazel write this test's COVERAGE_MANIFEST (the instrumented
        # sources of the app and its deps, as filtered).
        coverage_common.instrumented_files_info(ctx, dependency_attributes = ["app", "deps"]),
    ]

def _elixir_run_test_impl(ctx):
    default = _beam_test(ctx, "run", _closure(ctx), {
        "expr": ctx.attr.expr,
        "start": ctx.attr.start,
    })
    return [default]

def _elixir_iex_impl(ctx):
    default = _beam_test(ctx, "iex", _closure(ctx), {
        "start": ctx.attr.start,
    }, interactive = True)
    return [default]

def _elixir_format(ctx, tc, command, extra_spec = None):
    """The format test and the format fix: one formatter over one file set.

    Both run the driver's RulesElixir.Format on the same spec and runfiles:
    `srcs`, the plugins and import_deps, the config. The test compares each
    file with its formatted self; the fix writes it back into the workspace.

    Returns:
        DefaultInfo
    """

    # The code path: the plugins and, as `mix format` loads every dep before
    # it runs plugins (loadpaths), the deps they call into.
    lib_dirs = depset(transitive = [a[ErlangAppInfo].transitive_lib_dirs for a in ctx.attr.plugins + ctx.attr.deps])

    # import_deps: each label is a Hex package's files (`@hub//:<pkg>.files`);
    # its repo root holds the package's .formatter.exs.
    deps_paths = {}
    for target in ctx.attr.import_deps:
        files = target.files.to_list()
        if not files:
            fail("{}: import_deps entry {} has no files".format(ctx.label, target.label), stack_trace = False)
        root = files[0].owner.repo_root
        name = root.rpartition("__")[2] if "__" in root else target.label.name.removesuffix(".files")
        deps_paths[name] = runfiles_path(root)

    # Mix loads the project's config before every task, `mix format` included
    # (MIX_ENV=dev), and plugins read it: Spark.Formatter's section order and
    # remove_parens? live under `config :spark, :formatter`.
    config = ctx.attr.config[ElixirConfigInfo] if ctx.attr.config else None

    spec_file = ctx.actions.declare_file(ctx.label.name + "." + command + ".json")
    ctx.actions.write(spec_file, mnemonic = "ElixirSpec", content = json.encode({
        "project_dir": ctx.attr.project_dir or package_short_dir(ctx.label),
        "mix_exs": ctx.file.mix_exs.short_path if ctx.file.mix_exs else None,
        "code_paths": [d.short_path + "/ebin" for d in lib_dirs.to_list()],
        "deps_paths": deps_paths,
        "config": {"entry": config.entry.short_path, "env": "dev"} if config and config.entry else None,
    } | (extra_spec or {})))
    launcher = _write_launcher(ctx, tc, command, spec_file)
    runfiles = ctx.runfiles(
        files = ctx.files.srcs + [spec_file] + ([ctx.file.mix_exs] if ctx.file.mix_exs else []),
        transitive_files = depset(transitive = [lib_dirs, beam_inputs(tc)] + [t.files for t in ctx.attr.import_deps] +
                                               ([config.files] if config else [])),
    )
    return DefaultInfo(executable = launcher, runfiles = runfiles)

def _elixir_format_test_impl(ctx):
    return [_elixir_format(ctx, _test_toolchain(ctx), "format", {"fix_target": ctx.attr.fix_target})]

def _elixir_format_fix_impl(ctx):
    # `bazel run` runs it where Bazel runs: the default exec group's OTP, as
    # for elixir_iex, not the test group's.
    return [_elixir_format(ctx, ctx.toolchains[BEAM_TOOLCHAIN_TYPE], "format_fix")]

def _mix_lock_test_impl(ctx):
    tc = _test_toolchain(ctx)
    spec_file = ctx.actions.declare_file(ctx.label.name + ".lock.json")
    ctx.actions.write(spec_file, mnemonic = "ElixirSpec", content = json.encode({
        "project_dir": package_short_dir(ctx.label),
        "mix_exs": ctx.file.mix_exs.short_path,
        "lockfile": ctx.file.lock.short_path,
        "graph": [f.short_path for f in ctx.files.graph],
        "path_deps": [f.short_path for f in ctx.files.path_deps],
    }))
    launcher = _write_launcher(ctx, tc, "lock", spec_file)
    runfiles = ctx.runfiles(
        files = [spec_file, ctx.file.mix_exs, ctx.file.lock] + ctx.files.graph + ctx.files.path_deps,
        transitive_files = beam_inputs(tc),
    )
    return [DefaultInfo(executable = launcher, runfiles = runfiles)]

_COMMON_TEST_ATTRS = {
    "app": attr.label(providers = [ErlangAppInfo], mandatory = True, doc = "The application under test."),
    "deps": attr.label_list(providers = [ErlangAppInfo], doc = "Extra apps on the test code path."),
    "data": attr.label_list(allow_files = True, doc = "Fixtures, feature files, support .exs."),
    "config": attr.label(providers = [ElixirConfigInfo], doc = "The app's config."),
    "hub": attr.string(doc = "mix.lock hub for shared libraries (see //elixir/settings:hub)."),
    "mix_exs": attr.label(allow_single_file = ["mix.exs"]),
    "project_dir": attr.string(doc = "Working directory, relative to the runfiles root (defaults to the app's package)."),
    "services": attr.label_list(providers = [TestServiceInfo]),
    "env": attr.string_dict(doc = (
        "Environment variables, as a native test's `env`: " +
        "`{\"TOOL\": \"$(rootpath @multitool//tools/tailwindcss)\"}` with the label in `data`. " +
        "Location functions ($(rootpath), $(rlocationpath), their plural forms, and $(location) " +
        "and $(execpath), which mean $(rootpath) here) expand to absolute paths into the runfiles, " +
        "so they still hold after the driver changes into the project directory. They may name " +
        "`data`, `srcs`, `deps` and `app`. The rest of a value is shell-expanded (${TEST_TMPDIR}...)."
    )),
    "_config": attr.label(default = "//elixir/settings:config", providers = [ElixirConfigInfo]),
    "_env": attr.label(default = "//elixir/settings:env"),
}

elixir_test = rule(
    implementation = _elixir_test_impl,
    test = True,
    cfg = test_transition,
    attrs = _COMMON_TEST_ATTRS | {
        "srcs": attr.label_list(allow_files = [".exs"], doc = "Test files (*_test.exs)."),
        "test_helper": attr.label(allow_single_file = [".exs"]),
        "ecto_repos": attr.string_list(doc = "Repos to storage_up + migrate before the app starts."),
        "no_start": attr.bool(default = False, doc = "Do not start the app (mix test --no-start). `config :logger` then doesn't apply, as under Mix."),
        "allow_empty": attr.bool(default = False),
        "_kind": attr.string(default = "elixir_test"),
        # `bazel coverage`: Bazel runs this over the LCOV the runner writes to
        # $COVERAGE_DIR (one report per test; --combined_report merges them).
        # It runs inside the test action, so it is built for the test's
        # platform, as Bazel builds its own test wrapper.
        "_lcov_merger": attr.label(
            default = configuration_field(fragment = "coverage", name = "output_generator"),
            executable = True,
            cfg = config.exec(exec_group = "test"),
        ),
    },
    exec_groups = TEST_EXEC_GROUPS,
    toolchains = [BEAM_TOOLCHAIN_TYPE],
)

elixir_run_test = rule(
    implementation = _elixir_run_test_impl,
    test = True,
    cfg = test_transition,
    doc = "Evaluates `expr` with `app` loaded (not started); passes unless it raises.",
    attrs = _COMMON_TEST_ATTRS | {
        "expr": attr.string(mandatory = True, doc = "Elixir expression, as given to `mix run -e`."),
        "start": attr.bool(default = False, doc = "Start the app first (`mix run -e` without --no-start). Only then does `config :logger` apply, as under Mix."),
        "mix_env": attr.string(
            default = "test",
            values = ["dev", "test", "prod"],
            doc = "Mix env to compile and evaluate in (`mix precommit` aliases run in :test).",
        ),
        "_kind": attr.string(default = "elixir_run_test"),
    },
    exec_groups = TEST_EXEC_GROUPS,
    toolchains = [BEAM_TOOLCHAIN_TYPE],
)

elixir_iex = rule(
    implementation = _elixir_iex_impl,
    executable = True,
    cfg = test_transition,
    doc = """`iex -S mix` against the Bazel-built closure: `bazel run //apps/shop:iex`.

The app is compiled for `mix_env` (dev by default) against its config,
config/runtime.exs is loaded, and the app is started before the prompt.
Useful to poke at exactly what CI built and tested.""",
    attrs = _COMMON_TEST_ATTRS | {
        "start": attr.bool(default = True, doc = "Start the app (`iex -S mix`); False is `iex -S mix run --no-start`, where `config :logger` doesn't apply."),
        "mix_env": attr.string(default = "dev", values = ["dev", "test", "prod"]),
        "_kind": attr.string(default = "elixir_iex"),
    },
    toolchains = [BEAM_TOOLCHAIN_TYPE],
)

_FORMAT_ATTRS = {
    "srcs": attr.label_list(allow_files = True, doc = ".formatter.exs files and the sources they cover."),
    "import_deps": attr.label_list(allow_files = True, doc = "`@hub//:<pkg>.files` of each :import_deps package."),
    "plugins": attr.label_list(providers = [ErlangAppInfo], doc = "Apps providing :plugins modules."),
    "deps": attr.label_list(providers = [ErlangAppInfo], doc = "Apps the plugins call into, loaded as `mix format` loads deps."),
    "mix_exs": attr.label(allow_single_file = ["mix.exs"]),
    "project_dir": attr.string(doc = "Defaults to this package."),
    "config": attr.label(providers = [ElixirConfigInfo]),
    "hub": attr.string(),
}

elixir_format_test = rule(
    implementation = _elixir_format_test_impl,
    test = True,
    cfg = test_transition,
    doc = """`mix format --check-formatted` as a test.

    elixir_format_test(
        name = "format",
        srcs = [".formatter.exs"] + glob(["*.exs", "config/**", "lib/**", "test/**"]),
        import_deps = ["@shop_deps//:ecto.files", "@shop_deps//:phoenix.files"],
        plugins = ["@shop_deps//:phoenix_live_view"],   # Phoenix.LiveView.HTMLFormatter
        mix_exs = "mix.exs",
    )

`srcs` must include every .formatter.exs (root and subdirectories) and the
files its :inputs cover; files the inputs cover but srcs omit are not checked.
Name the .formatter.exs files explicitly: Bazel's glob only matches a file
starting with "." when the pattern does too, so `*.exs` and `**` skip them.
`config` is loaded (for MIX_ENV=dev) before formatting, as Mix loads it before
any task: plugins such as Spark.Formatter are configured there. `config` and
`hub` also pick the configuration the plugin apps compile in (set them as on
the app's test, to reuse that graph).

Before it runs plugins, `mix format` loads every dep. A plugin that calls into
them needs them in `deps`: Spark.Formatter calls each DSL that
`config :spark, :formatter` names (Ash.Resource...), so an Ash app sets
`deps = mix_deps()`.

elixir_format_fix, with the same attributes, writes the formatting back.""",
    attrs = _FORMAT_ATTRS | {
        "fix_target": attr.string(doc = "The elixir_format_fix a failure says to `bazel run` (mix_project sets it); otherwise it says `mix format`."),
        "_kind": attr.string(default = "elixir_format_test"),
    },
    exec_groups = TEST_EXEC_GROUPS,
)

elixir_format_fix = rule(
    implementation = _elixir_format_fix_impl,
    executable = True,
    cfg = test_transition,
    doc = """`mix format` under `bazel run`: writes the formatted files back.

    elixir_format_fix(
        name = "format_fix",
        # The same attributes as the elixir_format_test it fixes.
        srcs = [".formatter.exs"] + glob(["*.exs", "config/**", "lib/**", "test/**"]),
        import_deps = ["@shop_deps//:ecto.files", "@shop_deps//:phoenix.files"],
        plugins = ["@shop_deps//:phoenix_live_view"],
        mix_exs = "mix.exs",
        tags = ["manual"],
    )

`bazel run //apps/shop:format_fix` formats exactly the files elixir_format_test
checks with the same attributes, with the same formatter: the import_deps come
from the Hex package repos and the plugins are Bazel-built, so nothing needs
`mix deps.get`. Each file is read and written at its place in the workspace
(`$BUILD_WORKSPACE_DIRECTORY`), not through the runfiles. It prints the files
it changed, and exits 0 whether or not it changed any. A file that fails to
format is named and fails it, after the others are written.

The files are the .formatter.exs :inputs among `srcs`. With `srcs` a glob, as
mix_project() declares them, Bazel globs again whenever a directory's listing
changes, so a new file is formatted on the next `bazel run`. A file `srcs`
leaves out is neither checked nor fixed.""",
    attrs = _FORMAT_ATTRS | {
        "_kind": attr.string(default = "elixir_format_fix"),
    },
    toolchains = [BEAM_TOOLCHAIN_TYPE],
)

mix_lock_test = rule(
    implementation = _mix_lock_test_impl,
    test = True,
    doc = """`mix deps.unlock --unused` as a check: fails if mix.lock holds entries
nothing reaches (see RulesElixir.Lock for Mix's exact definition).

    mix_lock_test(
        name = "lock",
        lock = "mix.lock",
        mix_exs = "mix.exs",
        graph = "@shop_deps//:graph",              # the lock's resolved dependency graph
        path_deps = ["//packages/bus:mix.exs"],
    )""",
    attrs = {
        "lock": attr.label(allow_single_file = True, mandatory = True),
        "mix_exs": attr.label(allow_single_file = ["mix.exs"], mandatory = True),
        "graph": attr.label(allow_files = True, mandatory = True, doc = "The hub's `:graph` (rules_elixir.json per package)."),
        "path_deps": attr.label_list(allow_files = ["mix.exs"], doc = "mix.exs of every path dependency."),
        "_kind": attr.string(default = "mix_lock_test"),
    },
    exec_groups = TEST_EXEC_GROUPS,
)
