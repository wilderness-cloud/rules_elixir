"""elixir_release — an OTP release, assembled by Bazel.

    elixir_release(
        name = "release",
        app = ":shop",
        config = ":config",
        mix_exs = "mix.exs",           # reads `releases: [shop: [...]]`
        rel = glob(["rel/**"]),        # env.sh.eex, vm.args.eex, overlays/
        app_priv = {":assets": "static"},
    )

Produces the same tree `mix release` writes to _build/prod/rel/<name>
(bin/, erts-*/, lib/<app>-<vsn>/, releases/<vsn>/{start.boot,sys.config,
runtime.exs,vm.args,env.sh,consolidated/}) as a directory artifact. The whole
graph is compiled for env "prod" against the app's config; protocols are
consolidated over the *runtime* closure only (build-time deps like esbuild
never reach the release). `bazel run` on the target runs bin/<name>, so
`bazel run //apps/shop:release -- eval 'IO.puts(:ok)'` works.

`app_priv` places generated files (digested assets) into the root app's
priv/ inside the release — attached here, not on the app, because the assets
are themselves built from the app's compile output (LiveView colocated hooks).
"""

load(":beam_app.bzl", "ROOT_FLAGS", "package_dir", "root_settings")
load(":providers.bzl", "ElixirConfigInfo", "ErlangAppInfo")
load(":test.bzl", "consolidate_protocols")
load(":toolchain.bzl", "BEAM_TOOLCHAIN_TYPE", "RUNTIME_TOOLCHAIN_TYPE", "beam_base_args", "beam_inputs")

ElixirReleaseInfo = provider(
    doc = "An assembled OTP release.",
    fields = {
        "name": "string",
        "version": "string",
        "root": "File (directory): the release root",
        "app_name": "string: the root application",
    },
)

def _release_transition_impl(settings, attr):
    return root_settings(settings, attr, env = attr.env)

release_transition = transition(
    implementation = _release_transition_impl,
    inputs = ROOT_FLAGS,
    outputs = ROOT_FLAGS,
)

def _elixir_release_impl(ctx):
    tc = ctx.toolchains[BEAM_TOOLCHAIN_TYPE]

    # The OTP for the *target* platform: ERTS and OTP's own apps (crypto's
    # NIF, asn1, ...) are copied from here, not from the exec toolchain.
    target_otp = ctx.toolchains[RUNTIME_TOOLCHAIN_TYPE]
    app = ctx.attr.app[ErlangAppInfo]
    config = ctx.attr._config[ElixirConfigInfo]
    name = ctx.attr.release_name or app.app_name

    runtime = app.runtime_apps.to_list()
    lib_dirs = depset([r.lib_dir for r in runtime])
    consolidated = consolidate_protocols(ctx, tc, lib_dirs, ctx.label.name + ".consolidated")

    root = ctx.actions.declare_directory(ctx.label.name + "/" + name)

    app_priv = []
    for target, dest in ctx.attr.app_priv.items():
        for f in target.files.to_list():
            if f.is_directory:
                # A directory artifact's contents land directly under `dest`.
                app_priv.append([f.path, dest])
                continue
            rel = f.short_path
            pkg = target.label.package
            if pkg and rel.startswith(pkg + "/"):
                rel = rel[len(pkg) + 1:]
            app_priv.append([f.path, dest + "/" + rel if dest else rel])

    spec = {
        "name": name,
        "app": app.app_name,
        "version": ctx.attr.version or app.version,
        "out": root.path,
        "consolidated": consolidated.path,
        "code_paths": [d.path + "/ebin" for d in lib_dirs.to_list()],
        "deps_apps": [r.app_name for r in runtime],
        "project_dir": package_dir(ctx.attr.app.label),
        "mix_exs": ctx.file.mix_exs.path if ctx.file.mix_exs else None,
        "config_path": config.entry.path if config.entry else None,
        "runtime_config": config.runtime.path if config.runtime else None,
        "app_priv": app_priv,
        "target_otp_root": target_otp.root,
    }
    spec_file = ctx.actions.declare_file(ctx.label.name + ".release.json")
    ctx.actions.write(spec_file, json.encode(spec), mnemonic = "ElixirSpec")

    args = ctx.actions.args()
    args.add_all(beam_base_args(tc))
    args.add_all(["-s", "elixir", "start_cli", "-extra", tc.driver_run.path, "release", spec_file.path])

    extra = [f for t in ctx.attr.app_priv for f in t.files.to_list()]
    ctx.actions.run(
        executable = tc.erl,
        arguments = [args],
        inputs = depset(
            [spec_file, consolidated] + ctx.files.rel + extra +
            ([ctx.file.mix_exs] if ctx.file.mix_exs else []) +
            ([config.runtime] if config.runtime else []),
            transitive = [lib_dirs, config.files, beam_inputs(tc), target_otp.otp_files],
        ),
        outputs = [root],
        env = tc.env,
        mnemonic = "ElixirRelease",
        progress_message = "Assembling release %{label}",
    )

    launcher = ctx.actions.declare_file(ctx.label.name + ".run.sh")
    ctx.actions.write(launcher, mnemonic = "ElixirLauncher", content = """#!/usr/bin/env bash
# `bazel run` entry point: the release's own bin/{name}.
set -euo pipefail
exec "${{RUNFILES_DIR:-$0.runfiles}}/_main/{root}/bin/{name}" "$@"
""".format(root = root.short_path, name = name), is_executable = True)

    return [
        DefaultInfo(
            files = depset([root]),
            executable = launcher,
            runfiles = ctx.runfiles(files = [root]),
        ),
        ElixirReleaseInfo(name = name, version = spec["version"], root = root, app_name = app.app_name),
    ]

elixir_release = rule(
    implementation = _elixir_release_impl,
    executable = True,
    cfg = release_transition,
    attrs = {
        "app": attr.label(providers = [ErlangAppInfo], mandatory = True),
        "config": attr.label(providers = [ElixirConfigInfo]),
        "hub": attr.string(doc = "mix.lock hub for shared libraries (see //elixir/settings:hub)."),
        "mix_exs": attr.label(allow_single_file = ["mix.exs"], doc = "Provides the releases: config."),
        "release_name": attr.string(doc = "Which entry of releases: (defaults to the app name)."),
        "version": attr.string(doc = "Release version (defaults to the app's)."),
        "rel": attr.label_list(allow_files = True, doc = "The project's rel/ dir: *.eex templates and overlays/."),
        "app_priv": attr.label_keyed_string_dict(allow_files = True, doc = "Generated files → dir under the root app's priv/."),
        "env": attr.string(default = "prod", values = ["dev", "test", "prod"]),
        "_config": attr.label(default = "//elixir/settings:config", providers = [ElixirConfigInfo]),
    },
    toolchains = [BEAM_TOOLCHAIN_TYPE, RUNTIME_TOOLCHAIN_TYPE],
    provides = [ElixirReleaseInfo],
)
