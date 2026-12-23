"""nif_precompiled: a package's precompiled NIF for one target platform.

The precompiled shape of hex/native.bzl. Each (package, platform) pair is a
repository of its own, holding what the package publishes for that platform,
downloaded by the checksum the package pins. The package's generated BUILD
selects between them on the target platform, so a build fetches only those of
the platforms it builds for. This rule hands what one holds to the package's
elixir_app, through its precompiled_nif attribute:

  priv           cc_precompiler's artifact, unpacked: each file at its path
                 in the tarball, merged into the app's priv/ (a NIF may load
                 libraries beside it by relative rpath).
  rustler_cache  rustler_precompiled's artifacts, as published. It verifies
                 and unpacks them itself while the package compiles, from the
                 directory RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH names; `env`
                 holds its cross-compile variables, so it picks the target's.
"""

load(":beam_app.bzl", "package_dir")
load(":providers.bzl", "PrecompiledNifInfo")

def _nif_precompiled_impl(ctx):
    root = package_dir(ctx.label)
    prefix = ("" if root == "." else root + "/") + "priv/"
    priv = {}
    for f in ctx.files.priv:
        if not f.path.startswith(prefix):
            fail("{}: {} is not under {}".format(ctx.label, f.path, prefix), stack_trace = False)
        priv[f.path[len(prefix):]] = f

    env_paths = {}
    dirs = sorted({f.dirname: None for f in ctx.files.rustler_cache}.keys())
    if len(dirs) > 1:
        fail("{}: rustler_cache spans {}, not one directory".format(ctx.label, dirs), stack_trace = False)
    if dirs:
        env_paths["RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"] = dirs[0]

    files = depset(ctx.files.priv + ctx.files.rustler_cache)
    return [
        DefaultInfo(files = files),
        PrecompiledNifInfo(priv = priv, files = files, env = ctx.attr.env, env_paths = env_paths),
    ]

nif_precompiled = rule(
    implementation = _nif_precompiled_impl,
    doc = "A package's precompiled NIF for one platform, for elixir_app's precompiled_nif.",
    attrs = {
        "priv": attr.label_list(allow_files = True, doc = "Files under priv/ in this package, each kept at its path under it."),
        "rustler_cache": attr.label_list(allow_files = True, doc = "rustler_precompiled's artifacts, all in one directory."),
        "env": attr.string_dict(doc = "Compile environment (rustler_precompiled's TARGET_* variables)."),
    },
    provides = [PrecompiledNifInfo],
)
