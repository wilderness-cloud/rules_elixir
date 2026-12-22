"""Phoenix asset pipeline: what `mix assets.deploy` does, as Bazel actions.

    phoenix_assets(
        name = "assets",
        srcs = glob(["assets/**", "lib/**"]),     # bundle inputs + Tailwind @source
        build_path = ":shop",                     # LiveView colocated hooks/CSS
        node_deps = {                              # what NODE_PATH=deps resolves
            "@shop_deps//:phoenix.files": "phoenix",
            "@shop_deps//:heroicons.files": "heroicons",
        },
        esbuild = "@multitool//tools/esbuild",
        esbuild_args = ["js/app.js", "--bundle", "--outdir={out}/js", "--minify"],
        tailwind = "@multitool//tools/tailwindcss",
        tailwind_args = ["--input=assets/css/app.css", "--output={out}/css/app.css", "--minify"],
    )

    phoenix_digest(
        name = "static",
        srcs = glob(["priv/static/**"]),          # tracked static files
        assets = ":assets",                       # → priv/static/assets
        phoenix = "@shop_deps//:phoenix",
    )

The bundlers run exactly as the :esbuild / :tailwind config runs them under
Mix: from a copy of the project (assets/ is *copied*, not symlinked — plugins
resolve `__dirname/../../deps/...` and Node realpaths symlinks), with deps/
beside it and NODE_PATH = deps + the app's Mix build path. Binaries are the
pinned ones you pass in; nothing is downloaded at build time.

phoenix_digest runs Phoenix.Digester.compile/3 (the function `mix phx.digest`
wraps) in a BEAM action. Feed its output to elixir_release(app_priv = {":static": "static"}).
"""

load("//elixir/private:providers.bzl", "ErlangAppInfo")
load("//elixir/private:toolchain.bzl", "BEAM_TOOLCHAIN_TYPE", "beam_base_args", "beam_inputs")

def _pkg_relative(f, package):
    short = f.short_path
    prefix = package + "/" if package else ""
    if short.startswith(prefix):
        return short[len(prefix):]
    return None

def _repo_dir(files):
    for f in files:
        owner = f.owner
        parts = [p for p in [owner.repo_root, owner.package] if p]
        return "/".join(parts) if parts else "."
    return None

def _sh(s):
    return "'" + s.replace("'", "'\\''") + "'"

def _phoenix_assets_impl(ctx):
    out = ctx.actions.declare_directory(ctx.label.name)
    pkg = ctx.label.package

    copies = []
    for f in ctx.files.srcs:
        rel = _pkg_relative(f, pkg)
        if rel == None:
            fail("{}: {} is outside the package".format(ctx.label, f.short_path), stack_trace = False)
        copies.append("mkdir -p \"$P/$(dirname {rel})\" && cp -L {src} \"$P/\"{rel}".format(rel = _sh(rel), src = _sh(f.path)))

    links = []
    dep_files = []
    for target, name in ctx.attr.node_deps.items():
        files = target.files.to_list()
        dep_files.extend(files)
        links.append("ln -s \"$EXEC/\"{dir} \"$P/deps/\"{name}".format(dir = _sh(_repo_dir(files)), name = _sh(name)))

    build_path = []
    node_path = "$P/deps"
    if ctx.attr.build_path:
        groups = ctx.attr.build_path[OutputGroupInfo]
        if "build_path" not in groups:
            fail("{}: {} has no build_path output group (set capture_build_path = True)".format(ctx.label, ctx.attr.build_path.label), stack_trace = False)
        build_path = groups.build_path.to_list()
        node_path += ":$EXEC/" + build_path[0].path

    def run(tool, args, cwd):
        return "( cd \"$P/\"{cwd} && \"$EXEC/\"{tool} {args} )".format(
            cwd = _sh(cwd),
            tool = _sh(tool.path),
            args = " ".join([_sh(a.replace("{out}", "@@OUT@@")).replace("@@OUT@@", "'\"$OUT\"'") for a in args]),
        )

    steps = []
    if ctx.attr.esbuild_args:
        steps.append(run(ctx.executable.esbuild, ctx.attr.esbuild_args, ctx.attr.esbuild_cwd))
    if ctx.attr.tailwind_args:
        steps.append(run(ctx.executable.tailwind, ctx.attr.tailwind_args, ctx.attr.tailwind_cwd))

    script = "\n".join([
        "set -euo pipefail",
        "EXEC=\"$PWD\"",
        "OUT=\"$EXEC/{}\"".format(out.path),
        "STAGE=$(mktemp -d)",
        "trap 'rm -rf \"$STAGE\"' EXIT",
        "P=\"$STAGE/project\"",
        "mkdir -p \"$P/deps\"",
    ] + copies + links + [
        "export NODE_PATH=\"{}\"".format(node_path),
        "export NODE_ENV=production",
    ] + steps)

    tools = []
    if ctx.attr.esbuild_args:
        tools.append(ctx.executable.esbuild)
    if ctx.attr.tailwind_args:
        tools.append(ctx.executable.tailwind)

    ctx.actions.run_shell(
        command = script,
        inputs = depset(ctx.files.srcs + dep_files + build_path),
        tools = tools,
        outputs = [out],
        mnemonic = "PhoenixAssets",
        progress_message = "Bundling assets for %{label}",
    )
    return [DefaultInfo(files = depset([out]))]

phoenix_assets = rule(
    implementation = _phoenix_assets_impl,
    attrs = {
        "srcs": attr.label_list(allow_files = True, doc = "Project files the bundlers read (assets/**, lib/** for @source)."),
        "node_deps": attr.label_keyed_string_dict(allow_files = True, doc = "Package files → name under deps/ (NODE_PATH)."),
        "build_path": attr.label(doc = "elixir_app with capture_build_path = True (phoenix-colocated)."),
        "esbuild": attr.label(executable = True, cfg = "exec", allow_files = True),
        "esbuild_args": attr.string_list(doc = "The :esbuild profile's args; {out} is the output dir."),
        "esbuild_cwd": attr.string(default = "assets"),
        "tailwind": attr.label(executable = True, cfg = "exec", allow_files = True),
        "tailwind_args": attr.string_list(doc = "The :tailwind profile's args; {out} is the output dir."),
        "tailwind_cwd": attr.string(default = "."),
    },
)

def _phoenix_digest_impl(ctx):
    tc = ctx.toolchains[BEAM_TOOLCHAIN_TYPE]
    out = ctx.actions.declare_directory(ctx.label.name)
    phoenix = ctx.attr.phoenix[ErlangAppInfo]

    inputs = []
    for f in ctx.files.srcs:
        rel = _pkg_relative(f, ctx.label.package)
        if rel and rel.startswith(ctx.attr.strip_prefix + "/"):
            rel = rel[len(ctx.attr.strip_prefix) + 1:]
        inputs.append([f.path, rel])
    for f in ctx.files.assets:
        inputs.append([f.path, ctx.attr.assets_dir])

    spec = ctx.actions.declare_file(ctx.label.name + ".digest.json")
    ctx.actions.write(spec, mnemonic = "ElixirSpec", content = json.encode({
        "code_paths": [d.path + "/ebin" for d in phoenix.transitive_lib_dirs.to_list()],
        "inputs": inputs,
        "out": out.path,
    }))

    args = ctx.actions.args()
    args.add_all(beam_base_args(tc))
    args.add_all(["-s", "elixir", "start_cli", "-extra", tc.driver_run.path, "digest", spec.path])
    ctx.actions.run(
        executable = tc.erl,
        arguments = [args],
        inputs = depset([spec] + ctx.files.srcs + ctx.files.assets, transitive = [phoenix.transitive_lib_dirs, beam_inputs(tc)]),
        outputs = [out],
        env = tc.env,
        mnemonic = "PhoenixDigest",
        progress_message = "Digesting static assets for %{label}",
    )
    return [DefaultInfo(files = depset([out]))]

phoenix_digest = rule(
    implementation = _phoenix_digest_impl,
    attrs = {
        "srcs": attr.label_list(allow_files = True, doc = "Tracked static files (priv/static/**)."),
        "strip_prefix": attr.string(default = "priv/static"),
        "assets": attr.label_list(allow_files = True, doc = "phoenix_assets outputs."),
        "assets_dir": attr.string(default = "assets", doc = "Where the bundles land under static/."),
        "phoenix": attr.label(providers = [ErlangAppInfo], mandatory = True),
    },
    toolchains = [BEAM_TOOLCHAIN_TYPE],
)
