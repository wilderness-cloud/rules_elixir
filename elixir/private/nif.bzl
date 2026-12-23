"""nif_make: a package's own Makefile, run as elixir_make runs it, with Bazel's C toolchain.

The source shape of native.bzl. elixir_make runs `make` in the package with
CC, ERTS_INCLUDE_DIR and MIX_APP_PATH set, and the Makefile writes its NIF to
$(MIX_APP_PATH)/priv (or, in older ones, the package's own priv/). This does
the same in one action, with three differences that keep it hermetic:

  * CC and CXX are wrappers around the C toolchain Bazel resolved for the
    target platform (zig, say), carrying its flags. Makefiles often assign
    CFLAGS outright (exqlite's does), so flags in the environment would be
    lost; flags on the compiler survive.
  * make itself is pinned (@elixir_toolchains//:make), not the host's, and
    ERTS_INCLUDE_DIR and the erl_interface paths are the target's OTP's.
  * The package is copied to a scratch directory first: Makefiles write
    objects beside their sources, and sources are read-only inputs.

What lands in priv/ is the rule's output, a directory the app's extra_priv
merges into its own priv/.

The action takes the C toolchain's environment and execution requirements for
a C compile, as rules_cc's own actions do, plus the default shell environment.
apple_support's toolchain names there the Xcode and SDK its wrapped clang runs
with (XCODE_VERSION_OVERRIDE, APPLE_SDK_PLATFORM). Bazel turns those into
DEVELOPER_DIR and SDKROOT when it starts the action, as it does for a
cc_library's compiles, and the requirements keep the action on a Mac. zig
(hermetic_cc_toolchain) and Unix toolchains need neither.
"""

load("@rules_cc//cc:action_names.bzl", "ACTION_NAMES")
load("@rules_cc//cc:find_cc_toolchain.bzl", "CC_TOOLCHAIN_ATTRS", "find_cc_toolchain", "use_cc_toolchain")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load(":beam_app.bzl", "CONFIG_FLAG", "ENV_FLAG", "HUB_FLAG", "ROOTED_FLAG", "ROOT_FLAGS")

def _one_config_impl(_settings, _attr):
    return {
        CONFIG_FLAG: str(Label("//elixir/settings:no_config")),
        ENV_FLAG: "prod",
        HUB_FLAG: "",
        ROOTED_FLAG: False,
    }

# A NIF reads neither the Mix env nor the config (elixir_make runs it in :prod
# whatever the parent's env): build it once for every app, test and release
# that has it in priv/, not once per configuration they're built in.
_one_config = transition(
    implementation = _one_config_impl,
    inputs = [],
    outputs = ROOT_FLAGS,
)

def _sh(s):
    return "'" + s.replace("'", "'\\''") + "'"

_PATH_FLAGS = ["-I", "-isystem", "-iquote", "-idirafter", "-L", "-B", "--sysroot="]

def _shell_word(arg):
    """`arg` as a shell word, an execroot-relative path in it made absolute.

    The wrapper runs from the scratch directory, not the execroot.
    """
    for prefix in [""] + _PATH_FLAGS:
        if not arg.startswith(prefix):
            continue
        rest = arg[len(prefix):]
        if rest.startswith("external/") or rest.startswith("bazel-out/"):
            return (_sh(prefix) if prefix else "") + '"$EXECROOT"/' + _sh(rest)
    return _sh(arg)

def _wrapper(ctx, name, tool, flags):
    """A compiler with the toolchain's flags baked in."""
    exe = tool if tool.startswith("/") else '"$EXECROOT"/' + _sh(tool)
    out = ctx.actions.declare_file("{}_{}".format(ctx.label.name, name))
    ctx.actions.write(
        out,
        "#!/bin/sh\n" +
        # Build paths out of debug info and __FILE__: the scratch directory
        # differs every run, and the NIF should be byte-identical anyway.
        'exec {} {} "-ffile-prefix-map=$NIF_WORK=." "-ffile-prefix-map=$EXECROOT=." "$@"\n'.format(
            exe,
            " ".join([_shell_word(f) for f in flags]),
        ),
        is_executable = True,
        mnemonic = "ElixirNifWrapper",
    )
    return out

def _include_dir(target):
    """A cc_library's include directory (the source one, not its bazel-out twin)."""
    cc_ctx = target[CcInfo].compilation_context
    dirs = [d for d in cc_ctx.system_includes.to_list() + cc_ctx.includes.to_list() if d.endswith("/include")]
    for d in dirs:
        if not d.startswith("bazel-out/"):
            return d
    if dirs:
        return dirs[0]
    fail("{} has no include directory".format(target.label))

def _static_libs(target):
    """The prebuilt archives a cc_library links (ei's libei.a)."""
    libs = []
    for linker_input in target[CcInfo].linking_context.linker_inputs.to_list():
        for lib in linker_input.libraries:
            f = lib.static_library or lib.pic_static_library
            if f:
                libs.append(f)
    if not libs:
        fail("{} has no static library".format(target.label))
    return libs

# The target's OS and CPU as `uname -s` / `uname -m` name them (the script
# compares them with the host's to decide on CROSSCOMPILE).
_TARGET_OS = [("_linux", "Linux"), ("_macos", "Darwin")]
_TARGET_CPU = [("_x86_64", "x86_64"), ("_aarch64", "aarch64")]

def _target(ctx, choices):
    for attr, name in choices:
        if ctx.target_platform_has_constraint(getattr(ctx.attr, attr)[platform_common.ConstraintValueInfo]):
            return name
    return ""

def _variables(features, cc_toolchain, user_flags):
    return cc_common.create_compile_variables(
        feature_configuration = features,
        cc_toolchain = cc_toolchain,
        user_compile_flags = user_flags,
        use_pic = True,
    )

def _command_line(features, action, variables):
    return cc_common.get_memory_inefficient_command_line(
        feature_configuration = features,
        action_name = action,
        variables = variables,
    )

def _tool(features, action):
    return cc_common.get_tool_for_action(feature_configuration = features, action_name = action)

def _nif_make_impl(ctx):
    cc_toolchain = find_cc_toolchain(ctx)
    features = cc_common.configure_features(
        ctx = ctx,
        cc_toolchain = cc_toolchain,
        requested_features = ctx.features,
        unsupported_features = ctx.disabled_features,
    )

    cpp = ctx.fragments.cpp
    c_vars = _variables(features, cc_toolchain, cpp.copts + cpp.conlyopts)
    cxx_vars = _variables(features, cc_toolchain, cpp.copts + cpp.cxxopts)
    cc = _wrapper(ctx, "cc", _tool(features, ACTION_NAMES.c_compile), _command_line(features, ACTION_NAMES.c_compile, c_vars))
    cxx = _wrapper(ctx, "cxx", _tool(features, ACTION_NAMES.cpp_compile), _command_line(features, ACTION_NAMES.cpp_compile, cxx_vars))
    ar = _tool(features, ACTION_NAMES.cpp_link_static_library)

    out = ctx.actions.declare_directory(ctx.label.name)
    package_dir = "/".join([p for p in [ctx.label.workspace_root, ctx.label.package] if p]) or "."
    erts = _include_dir(ctx.attr.erts_headers)
    ei_include = _include_dir(ctx.attr.ei)
    ei_libs = _static_libs(ctx.attr.ei)
    target_os = _target(ctx, _TARGET_OS)
    target_cpu = _target(ctx, _TARGET_CPU)
    crosscompile = (target_cpu or "unknown") + "-linux-gnu"

    exports = "\n".join([
        "export {}={}".format(k, _sh(v))
        for k, v in sorted(ctx.attr.env.items())
    ])
    script = ctx.actions.declare_file(ctx.label.name + "_make.sh")
    ctx.actions.write(script, """\
#!/usr/bin/env bash
set -euo pipefail
export EXECROOT="$PWD"
out="$EXECROOT/$1" pkg="$EXECROOT/$2" make="$EXECROOT/$3"
shift 3
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export NIF_WORK="$work"

cp -RL "$pkg/." "$work/src"
chmod -R u+w "$work/src"
mkdir -p "$work/app/ebin"

# What elixir_make exports (ElixirMake.Compiler's default_env), for this
# package compiled in :prod, with the target's OTP rather than the running one.
export CC="$EXECROOT/"{cc} CXX="$EXECROOT/"{cxx} AR={ar}
export ERTS_INCLUDE_DIR="$EXECROOT/"{erts}
export ERL_EI_INCLUDE_DIR="$EXECROOT/"{ei_include} ERL_EI_LIBDIR="$EXECROOT/"{ei_libdir}
export ERL_INTERFACE_INCLUDE_DIR="$ERL_EI_INCLUDE_DIR" ERL_INTERFACE_LIB_DIR="$ERL_EI_LIBDIR"
unset BINDIR ROOTDIR PROGNAME EMU
export MIX_ENV=prod MIX_TARGET=host
export MIX_APP_PATH="$work/app" MIX_COMPILE_PATH="$work/app/ebin"
export MIX_BUILD_PATH="$work/build" MIX_DEPS_PATH="$work/deps"
export MIX_CONSOLIDATION_PATH="$work/build/consolidated" MIX_MANIFEST_PATH="$work/app/.mix"
# Makefiles pick their flags from `uname`, this host's, unless CROSSCOMPILE
# is set. That convention (Nerves') means a Linux target, so set it for any
# Linux target this host isn't (arm64 from amd64, Linux images from a Mac).
# Linking a macOS NIF takes Darwin's flags, which only a Mac's uname gives.
host_os="$(uname -s)" host_cpu="$(uname -m)"
if [ "$host_cpu" = arm64 ]; then host_cpu=aarch64; fi
case {target_os} in
  Linux)
    if [ "$host_os" != Linux ] || [ "$host_cpu" != {target_cpu} ]; then
      export CROSSCOMPILE={crosscompile}
    fi
    ;;
  Darwin)
    if [ "$host_os" != Darwin ]; then
      echo "rules_elixir: {label}: building a macOS NIF from source needs a Mac (this is $host_os). Build it on one, or fetch it precompiled." >&2
      exit 1
    fi
    ;;
esac
{exports}

# Older Makefiles write to the package's own priv/ rather than MIX_APP_PATH's:
# what they add there is output too, what was already there is the package's.
list_priv() {{ if [ -d "$work/src/priv" ]; then (cd "$work/src/priv" && find . -type f | sort); fi; }}
list_priv > "$work/priv.before"

# Quiet unless it fails: Bazel shows a passing action's output as noise.
if ! (cd "$work/src"/{cwd} && "$make" -f {makefile} "$@") >"$work/make.log" 2>&1; then
  cat "$work/make.log" >&2
  echo "rules_elixir: {label}: the Makefile failed (output above)" >&2
  exit 1
fi

mkdir -p "$out"
if [ -d "$work/app/priv" ]; then
  cp -RL "$work/app/priv/." "$out/"
fi
list_priv | comm -13 "$work/priv.before" - | while read -r f; do
  mkdir -p "$out/$(dirname "$f")"
  cp -L "$work/src/priv/$f" "$out/$f"
done
if [ -z "$(ls -A "$out")" ]; then
  echo "rules_elixir: {label}: the Makefile put nothing in priv/" >&2
  exit 1
fi
""".format(
        cc = _sh(cc.path),
        cxx = _sh(cxx.path),
        ar = ('"$EXECROOT/"' + _sh(ar)) if not ar.startswith("/") else _sh(ar),
        erts = _sh(erts),
        ei_include = _sh(ei_include),
        ei_libdir = _sh(ei_libs[0].dirname),
        target_os = _sh(target_os),
        target_cpu = _sh(target_cpu),
        crosscompile = _sh(crosscompile),
        exports = exports,
        cwd = _sh(ctx.attr.cwd),
        makefile = _sh(ctx.attr.makefile),
        label = str(ctx.label),
    ), is_executable = True, mnemonic = "ElixirNifScript")

    env = cc_common.get_environment_variables(
        feature_configuration = features,
        action_name = ACTION_NAMES.c_compile,
        variables = c_vars,
    )
    requirements = cc_common.get_execution_requirements(
        feature_configuration = features,
        action_name = ACTION_NAMES.c_compile,
    )
    ctx.actions.run(
        executable = script,
        arguments = [out.path, package_dir, ctx.file.make.path] + ctx.attr.targets,
        inputs = depset(
            ctx.files.srcs + [ctx.file.make, cc, cxx] + ei_libs,
            transitive = [
                cc_toolchain.all_files,
                ctx.attr.erts_headers[CcInfo].compilation_context.headers,
                ctx.attr.ei[CcInfo].compilation_context.headers,
            ],
        ),
        outputs = [out],
        env = env,
        execution_requirements = {r: "" for r in requirements},
        use_default_shell_env = True,
        mnemonic = "ElixirNifMake",
        progress_message = "Running the Makefile of %{label}",
    )
    return [DefaultInfo(files = depset([out]))]

nif_make = rule(
    implementation = _nif_make_impl,
    cfg = _one_config,
    doc = "Runs a package's Makefile as elixir_make would; outputs what it puts in priv/.",
    attrs = {
        "srcs": attr.label_list(allow_files = True, doc = "The package's files."),
        "makefile": attr.string(default = "Makefile", doc = "mix.exs make_makefile."),
        "targets": attr.string_list(doc = "mix.exs make_targets."),
        "cwd": attr.string(default = ".", doc = "mix.exs make_cwd."),
        "env": attr.string_dict(doc = "mix.exs make_env."),
        "erts_headers": attr.label(mandatory = True, providers = [CcInfo], doc = "@elixir_toolchains//:erts_headers"),
        "ei": attr.label(mandatory = True, providers = [CcInfo], doc = "@elixir_toolchains//:ei (erl_interface)"),
        "make": attr.label(mandatory = True, allow_single_file = True, cfg = "exec", doc = "@elixir_toolchains//:make"),
        "_linux": attr.label(default = "@platforms//os:linux"),
        "_macos": attr.label(default = "@platforms//os:macos"),
        "_x86_64": attr.label(default = "@platforms//cpu:x86_64"),
        "_aarch64": attr.label(default = "@platforms//cpu:aarch64"),
    } | CC_TOOLCHAIN_ATTRS,
    toolchains = use_cc_toolchain(),
    fragments = ["cpp"],
)
