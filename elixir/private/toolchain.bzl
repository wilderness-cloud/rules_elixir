"""The BEAM toolchain: an OTP installation + the Elixir built for it + the
rules_elixir driver, precompiled once per exec platform.

Every BEAM action is one `erl` invocation:

    <otp>/bin/erl -noshell -noinput -boot <otp>/bin/no_dot_erlang +fnu \\
        -elixir_root <elixir>/lib -pa <elixir>/lib/*/ebin -pa <driver>/ebin \\
        -s elixir start_cli -extra <driver>/run.exs <command> <spec.json>

No wrapper shells, no `bin/elixir` (whose `readlink -f` would escape the
sandbox), no ~/.erlang (`no_dot_erlang` boot), no host PATH lookups.
"""

# Labels, not strings: they name this module whatever a user's MODULE.bazel
# calls it (bazel_dep's repo_name).
BEAM_TOOLCHAIN_TYPE = Label("//elixir:toolchain_type")
RUNTIME_TOOLCHAIN_TYPE = Label("//elixir:runtime_toolchain_type")

def _beam_runtime_impl(ctx):
    erl = ctx.file.erl
    return [platform_common.ToolchainInfo(
        otp_files = depset(ctx.files.otp),
        root = _dirname(_dirname(erl.path)),
        erl = erl,
    )]

beam_runtime = rule(
    implementation = _beam_runtime_impl,
    doc = "The OTP installation a release targets (see runtime_toolchain_type).",
    attrs = {
        "otp": attr.label(allow_files = True, mandatory = True),
        "erl": attr.label(allow_single_file = True, mandatory = True),
    },
)

_ELIXIR_APPS = ["elixir", "eex", "logger", "ex_unit", "iex", "mix"]

def _dirname(path):
    return path.rpartition("/")[0]

def beam_base_args(tc, driver = True):
    """The erl argument prefix shared by every BEAM action.

    Args:
        tc: the resolved toolchain (ctx.toolchains[BEAM_TOOLCHAIN_TYPE]).
        driver: put the precompiled rules_elixir driver on the code path.

    Returns:
        list of strings.
    """
    args = [
        "-noshell",
        "-noinput",
        "-boot",
        tc.boot_stem,
        "+fnu",
        # Generous async/dirty pools; compile actions are CPU-bound in one VM.
        "+sbwt",
        "none",
        "-elixir_root",
        tc.elixir_root + "/lib",
    ]
    for app in _ELIXIR_APPS:
        args.extend(["-pa", "{}/lib/{}/ebin".format(tc.elixir_root, app)])
    if driver:
        args.extend(["-pa", tc.driver_ebin.path])
    return args

def runfiles_path(path):
    """Execroot path of a source file → path relative to the main runfiles dir."""
    if path.startswith("external/"):
        return "../" + path[len("external/"):]
    return path

def beam_runfiles_args(tc):
    """beam_base_args for a launcher running from `<runfiles>/_main`."""
    args = [
        "-noshell",
        "-noinput",
        "-boot",
        runfiles_path(tc.boot_stem),
        "+fnu",
        "-elixir_root",
        runfiles_path(tc.elixir_root) + "/lib",
    ]
    for app in _ELIXIR_APPS:
        args.extend(["-pa", "{}/lib/{}/ebin".format(runfiles_path(tc.elixir_root), app)])
    args.extend(["-pa", tc.driver_ebin.short_path])
    return args

def beam_inputs(tc, driver = True):
    """Every file a BEAM action needs from the toolchain."""
    direct = [tc.erl, tc.boot]
    if driver:
        direct.append(tc.driver_ebin)
        direct.append(tc.driver_run)
    return depset(direct, transitive = [tc.otp_files, tc.elixir_files])

def _beam_env(locale):
    """The environment of every BEAM action and test (the toolchain's `env`)."""
    return {
        # Elixir refuses to compile non-ASCII source names under a latin1 VM, and
        # warns on every boot without a UTF-8 locale.
        "LANG": locale,
        "LC_ALL": locale,
        "ELIXIR_ERL_OPTIONS": "",
        "ERL_AFLAGS": "",
        "ERL_FLAGS": "",
        "ERL_ZFLAGS": "",
    }

_ERLANG_ATTRS = {
    "otp": attr.label(allow_files = True, mandatory = True),
    "erl": attr.label(allow_single_file = True, mandatory = True),
    "boot": attr.label(allow_single_file = True, mandatory = True),
    "elixir": attr.label(allow_files = True, mandatory = True),
    "elixir_version_file": attr.label(allow_single_file = True, mandatory = True),
    "locale": attr.string(default = "C.UTF-8", doc = "A UTF-8 locale the exec platform has."),
}

def _beam_driver_impl(ctx):
    erl = ctx.file.erl
    boot_stem = ctx.file.boot.path[:-len(".boot")]
    elixir_root = _dirname(ctx.file.elixir_version_file.path)

    # Plain `elixirc` over driver/*.ex.
    driver_ebin = ctx.actions.declare_directory(ctx.label.name + "_ebin")
    args = ctx.actions.args()
    args.add_all([
        "-noshell",
        "-noinput",
        "-boot",
        boot_stem,
        "+fnu",
        "-elixir_root",
        elixir_root + "/lib",
    ])
    for app in _ELIXIR_APPS:
        args.add_all(["-pa", "{}/lib/{}/ebin".format(elixir_root, app)])
    args.add_all(["-s", "elixir", "start_cli", "-extra", "+elixirc", "--ignore-module-conflict", "-o", driver_ebin.path])
    args.add_all(ctx.files.driver_srcs)
    ctx.actions.run(
        executable = erl,
        arguments = [args],
        inputs = depset(ctx.files.driver_srcs + [ctx.file.boot, ctx.file.elixir_version_file], transitive = [
            depset(ctx.files.otp),
            depset(ctx.files.elixir),
        ]),
        outputs = [driver_ebin],
        env = _beam_env(ctx.attr.locale),
        mnemonic = "ElixirDriver",
        progress_message = "Compiling the rules_elixir driver",
    )
    return [DefaultInfo(files = depset([driver_ebin]))]

beam_driver = rule(
    implementation = _beam_driver_impl,
    doc = """The rules_elixir driver (driver/*.ex), compiled once per exec platform.

beam_toolchain takes it in the exec configuration. There the Mix env, config
and hub flags are back at their defaults (scope = "target"), so every root
app's configuration shares this one compile rather than each repeating it.""",
    attrs = _ERLANG_ATTRS | {
        "driver_srcs": attr.label(
            allow_files = [".ex"],
            default = Label("//elixir/private/driver:srcs"),
        ),
    },
)

def _beam_toolchain_impl(ctx):
    env = _beam_env(ctx.attr.locale)
    erl = ctx.file.erl
    boot = ctx.file.boot
    otp_root = _dirname(_dirname(erl.path))
    elixir_root = _dirname(ctx.file.elixir_version_file.path)
    boot_stem = boot.path[:-len(".boot")]

    otp_major = ctx.attr.otp_version.split(".")[0]
    return [platform_common.ToolchainInfo(
        env = env,
        erl = erl,
        boot = boot,
        boot_stem = boot_stem,
        otp_root = otp_root,
        otp_files = depset(ctx.files.otp),
        erts_files = depset(ctx.files.erts),
        elixir_root = elixir_root,
        elixir_files = depset(ctx.files.elixir + [ctx.file.elixir_version_file]),
        otp_version = ctx.attr.otp_version,
        otp_release = otp_major,
        elixir_version = ctx.attr.elixir_version,
        driver_ebin = ctx.file.driver,
        driver_run = ctx.file.driver_run,
    )]

beam_toolchain = rule(
    implementation = _beam_toolchain_impl,
    attrs = _ERLANG_ATTRS | {
        "erts": attr.label(allow_files = True, mandatory = True),
        "otp_version": attr.string(mandatory = True),
        "elixir_version": attr.string(mandatory = True),
        "driver": attr.label(
            allow_single_file = True,
            cfg = "exec",
            mandatory = True,
            doc = "A beam_driver for the same OTP and Elixir.",
        ),
        "driver_run": attr.label(
            allow_single_file = True,
            default = Label("//elixir/private/driver:run.exs"),
        ),
    },
)
