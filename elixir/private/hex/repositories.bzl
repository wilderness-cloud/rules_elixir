"""Repository rules for Hex and git dependencies, and the per-lockfile hub.

Each mix.lock becomes a hub (`@<hub>`) of aliases over per-package repos
(`@<hub>__<app>`). A package repo:

  1. fetches the package — repo.hex.pm tarball by its *outer* checksum
     (the last hash in the lock entry), or a git archive at the locked rev;
  2. runs the inspector (inspect.exs) with the host BEAM toolchain to read
     its mix.exs / rebar.config;
  3. writes a BUILD file with an elixir_app / erlang_app whose deps point at
     sibling repos of the same hub.

Package repos are per hub rather than shared across hubs: a package's deps
are whatever versions *that* lock resolved, and (via the config transition)
every root compiles its graph under its own config anyway. Downloads are still
shared through the repository cache, keyed by checksum.

Given the lock's mix.exs, the hub also evaluates it once per Mix env
(project.exs) and exposes its deps as `@<hub>//:mix.bzl` (see mix_project.bzl).
"""

load("//elixir/private:mix_project.bzl", "render_mix_bzl")
load("//elixir/private:repositories.bzl", "PLATFORMS", "host_platform")
load(":native.bzl", "MAKE_TRIPLES", "NATIVE_CHOICES", "RUSTLER_TRIPLES", "missing_nif_build", "native_plan", "nif_make_build", "parse_checksum_file")

_ELIXIR_APPS = ["elixir", "eex", "logger", "ex_unit", "iex", "mix"]

# A GIT_DIR exported by a git hook (running Bazel from pre-push, say) would
# point `git init .` at the developer's checkout instead of the repository.
_UNSET_GIT_ENV = {name: None for name in [
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_WORK_TREE",
]}

def _run_script(rctx, script, args, what):
    """Runs an .exs with the host BEAM toolchain, in the repository's directory."""
    host = host_platform(rctx.os)
    erl = None
    for label, plat in rctx.attr.erl.items():
        if plat == host:
            # Only this OTP is fetched: the other labels are never resolved.
            erl = rctx.path(label)
    if erl == None:
        fail("rules_elixir: this host is {}, which elixir.toolchain(otp_sha256 = ...) has no checksum for".format(host), stack_trace = False)

    boot = str(erl.dirname.get_child("no_dot_erlang"))
    ex_lib = rctx.path(rctx.attr.elixir_version_file).dirname.get_child("lib")
    cmd = [erl, "-noshell", "-noinput", "-boot", boot, "+fnu", "-elixir_root", str(ex_lib)]
    for app in _ELIXIR_APPS:
        cmd.extend(["-pa", str(ex_lib.get_child(app).get_child("ebin"))])
    rctx.file("_rules_elixir/home/.keep", "")
    cmd.extend(["-s", "elixir", "start_cli", "-extra", str(rctx.path(script))] + [str(a) for a in args])

    # Nothing from the developer's shell but PATH. rctx.execute inherits the
    # client environment, Bazel never sees it change, and these repositories
    # are cached for every workspace on the machine: an ERL_FLAGS or MIX_HOME,
    # or a variable a mix.exs reads (exqlite's EXQLITE_USE_SYSTEM switches it
    # to the system SQLite), would make one depend on the shell it was
    # fetched from.
    env_tool = rctx.which("env")
    if env_tool == None:
        fail("rules_elixir: no `env` on PATH, to run {} with a clean environment".format(what), stack_trace = False)
    env = {
        "HOME": str(rctx.path("_rules_elixir/home")),
        "LANG": PLATFORMS[host].locale,
        "LC_ALL": PLATFORMS[host].locale,
        "MIX_ENV": "prod",
        "PATH": rctx.os.environ.get("PATH", "/usr/bin:/bin"),
    }
    res = rctx.execute(
        [env_tool, "-i"] + ["{}={}".format(k, v) for k, v in sorted(env.items())] + cmd,
        working_directory = str(rctx.path(".")),
        timeout = 300,
    )
    if res.return_code != 0:
        fail("rules_elixir: {} failed:\n{}\n{}".format(what, res.stdout, res.stderr), stack_trace = False)

def _inspect(rctx):
    out = rctx.path("_rules_elixir/inspect.json")
    build_tools = ",".join(getattr(rctx.attr, "build_tools", []))
    _run_script(rctx, rctx.attr._inspect, [rctx.path("."), out, build_tools, rctx.attr.app], "inspecting " + rctx.attr.app)
    return json.decode(rctx.read(out))

def _dep_label(hub, app):
    return "@{}__{}//:{}".format(hub, app, app)

def _apply_patches(rctx):
    for patch in rctx.attr.patches:
        rctx.patch(patch, strip = rctx.attr.patch_strip)

def _starlark_list(items):
    if not items:
        return "[]"
    return "[\n" + "".join(["        {},\n".format(repr(i)) for i in items]) + "    ]"

def _fetch_rustler_precompiled(rctx, art, version, platforms, compile_env, env_by_platform):
    """rustler_precompiled: puts each platform's artifact where it looks first.

    Returns:
        {platform: what was looked for}, for the platforms it publishes nothing for.
    """
    missing = {}
    base_url = art.get("base_url")
    if not base_url:
        fail(
            ("rules_elixir: {} uses rustler_precompiled, but its `use RustlerPrecompiled` base_url " +
             "isn't a plain string and it links no GitHub repository. Give it a build_file or " +
             "extra_priv with elixir.override(app = \"{}\", ...).").format(rctx.attr.app, rctx.attr.app),
            stack_trace = False,
        )
    base_url = base_url.replace("{version}", version).rstrip("/")
    for checksum_file in art["checksum_files"]:
        sums = parse_checksum_file(rctx.read(checksum_file))
        for plat in platforms:
            triple = RUSTLER_TRIPLES[plat]
            files = [f for f in sums if "-" + triple + "." in f]
            if not files:
                missing[plat] = triple
                continue
            for f in files:
                rctx.download(url = base_url + "/" + f, output = "_rustler_precompiled/" + f, sha256 = sums[f])

            # rustler_precompiled's cross-compile override (the Nerves vars):
            # pick the target's artifact, not the build host's. Darwin triples
            # have no ABI part, and nothing can unset a Linux host's, so macOS
            # targets have to be built on a Mac.
            env_by_platform[plat] = dict(zip(
                ["TARGET_ARCH", "TARGET_VENDOR", "TARGET_OS", "TARGET_ABI"],
                triple.split("-"),
            ))

    # Relative to the package root — the compile action's working dir.
    compile_env["RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"] = "_rustler_precompiled"
    return missing

def _nif_version(name):
    """The (major, minor) of an artifact name's "nif-X.Y", or (0, 0)."""
    i = name.find("nif-")
    if i < 0:
        return (0, 0)
    parts = name[i + len("nif-"):].split("-")[0].split(".")
    if len(parts) < 2 or not parts[0].isdigit() or not parts[1].isdigit():
        return (0, 0)
    return (int(parts[0]), int(parts[1]))

def _files_under(rctx, root):
    """Every file under `root`, as paths relative to it, sorted."""
    base = str(rctx.path(root))
    found = []
    todo = [rctx.path(root)]

    # Starlark has no while; this bounds the directories walked.
    for _ in range(100000):
        if not todo:
            break
        for p in todo.pop().readdir():
            if p.is_dir:
                todo.append(p)
            else:
                found.append(str(p)[len(base) + 1:])
    return sorted(found)

def _fetch_make_precompiled(rctx, art, platforms, nif_version, priv_by_platform):
    """cc_precompiler: unpacks each platform's artifact, chosen at build time.

    Returns:
        {platform: what was looked for}, for the platforms it publishes nothing for.
    """
    sums = parse_checksum_file(rctx.read(art["checksum_file"]))
    url = art["url"]
    missing = {}
    for plat in platforms:
        triple = MAKE_TRIPLES[plat]

        # As elixir_make picks: the highest NIF version listed (by number,
        # 2.17 over 2.9) that the toolchain's OTP loads.
        candidates = sorted(
            sorted([f for f in sums if "-" + triple + "-" in f and _nif_version(f) <= nif_version]),
            key = _nif_version,
        )
        if not candidates:
            missing[plat] = "{}, NIF {}.{} or older".format(triple, nif_version[0], nif_version[1])
            continue
        f = candidates[-1]
        out = "_precompiled/" + plat
        rctx.download_and_extract(
            url = url.replace("@{artefact_filename}", f) if "@{artefact_filename}" in url else url.rstrip("/") + "/" + f,
            sha256 = sums[f],
            output = out,
        )

        # Each file at its path in the tarball (priv/'s layout: a NIF may
        # load libraries beside it by relative rpath).
        files = _files_under(rctx, out)
        if not files:
            fail("rules_elixir: {}'s precompiled {} is empty".format(rctx.attr.app, f), stack_trace = False)
        priv_by_platform[plat] = {"{}/{}".format(out, rel): rel for rel in files}
    return missing

def _native(rctx, info):
    """Provides the package's native half, in the shape native.bzl picks.

    Precompiled artifacts are fetched for *every* platform the toolchain
    declares (each by its pinned checksum) and selected at build time on the
    target platform, so a linux_arm64 release built on an amd64 host, or on a
    Mac, gets arm64 Linux NIFs.

    Returns:
        struct(load_stmt, build_append, priv, priv_by_platform, compile_env, compile_env_by_platform)
    """
    compile_env = dict(rctx.attr.compile_env)
    build_append = []
    priv = {}
    priv_by_platform = {}
    env_by_platform = {}
    load_stmt = ""

    # A build_file or extra_priv is the workspace providing it itself.
    if not rctx.attr.build_file and not rctx.attr.extra_priv:
        plan = native_plan(rctx.attr.app, info.get("native"), rctx.attr.native)
        if plan.error:
            fail(plan.error, stack_trace = False)
        version = info.get("version") or rctx.attr.version
        nif_version = _nif_version("nif-" + info.get("nif_version", "2.17"))
        platforms = sorted(rctx.attr.erl.values())
        missing = {}
        for art in plan.precompiled:
            if art["kind"] == "rustler":
                missing.update(_fetch_rustler_precompiled(rctx, art, version, platforms, compile_env, env_by_platform))
            else:
                missing.update(_fetch_make_precompiled(rctx, art, platforms, nif_version, priv_by_platform))

        # A platform the package publishes nothing for: its Makefile there, if
        # it has one; else a target that fails only when building for it.
        for plat, what in sorted(missing.items()):
            if plan.fallback:
                priv_by_platform[plat] = {":native": "."}
            else:
                label, body = missing_nif_build(rctx.attr.app, plat, what)
                build_append.append(body)
                priv_by_platform[plat] = {label: "."}

        # A select() needs a branch for every platform, or building for the
        # others fails on no_match_error.
        for by_platform in [priv_by_platform, env_by_platform]:
            if by_platform:
                for plat in platforms:
                    by_platform.setdefault(plat, {})
        if plan.make or (missing and plan.fallback):
            load_stmt, body, make_priv = nif_make_build(plan.make or plan.fallback)
            build_append.append(body)
            if plan.make:
                priv = make_priv

    return struct(
        load_stmt = load_stmt,
        build_append = "\n".join(build_append),
        priv = priv,
        priv_by_platform = priv_by_platform,
        compile_env = compile_env,
        compile_env_by_platform = env_by_platform,
    )

def _platform_select(base, by_platform):
    """`base`, or a select() over target platforms merging base with each entry."""
    if not by_platform:
        return repr(base)
    branches = {}
    for plat, extra in by_platform.items():
        merged = dict(base)
        merged.update(extra)
        branches["@rules_elixir//elixir/platforms:" + plat] = merged

    # No default: another platform's NIF would build, then fail to load.
    return "select({}, no_match_error = {})".format(
        repr(branches),
        repr("rules_elixir: the target platform is none of those in elixir.toolchain(otp_sha256 = ...): " + ", ".join(by_platform)),
    )

def _write_graph(rctx, deps, optional):
    """rules_elixir.json: what this package depends on, as Mix's converger sees it.

    `deps` are every dependency present in the lock (runtime or not — Mix
    keeps a build-only dep locked too); `optional` the ones the package
    declares optional, which only count when something else requires them.
    """
    rctx.file("rules_elixir.json", json.encode({
        "app": rctx.attr.app,
        "deps": sorted(deps),
        "optional": sorted(optional),
    }))

def _write_build(rctx, info, deps, build_deps, optional, native):
    hub = rctx.attr.hub
    app = rctx.attr.app
    tool = info.get("build_tool")
    header = [
        "# Generated by rules_elixir from {} (build tool: {}).".format(rctx.attr.source, tool),
        'package(default_visibility = ["//visibility:public"])',
        "",
        "filegroup(",
        '    name = "files",',
        '    srcs = glob(["**"], exclude = ["BUILD.bazel", "REPO.bazel", "WORKSPACE", "WORKSPACE.bazel", "_rules_elixir/**", "rules_elixir.json"]),',
        ")",
        "",
        "# This package's edges in the lock's dependency graph (mix_lock_test).",
        'exports_files(["rules_elixir.json"])',
        "",
    ]

    if rctx.attr.build_file:
        rctx.file("BUILD.bazel", "\n".join(header) + "\n" + rctx.read(rctx.attr.build_file))
        return

    if tool == "none" or info.get("app") == "" or not info.get("app"):
        # Not a BEAM project (heroicons, daisyui, ...): its files are its API.
        rctx.file("BUILD.bazel", "\n".join(header) + """
alias(
    name = "{app}",
    actual = ":files",
)
""".format(app = app))
        return

    if tool not in ["mix", "rebar3"]:
        fail(
            ("rules_elixir: {} builds with {}, which has no generated rule; give it a " +
             "build_file with elixir.override(...)").format(app, tool),
            stack_trace = False,
        )

    rule = "elixir_app" if tool == "mix" else "erlang_app"
    extra_priv = {str(k): v for k, v in rctx.attr.extra_priv.items()}
    extra_priv.update(native.priv)
    compile_env = native.compile_env
    priv_by_platform = native.priv_by_platform
    env_by_platform = native.compile_env_by_platform
    lines = header + [
        'load("@rules_elixir//elixir:defs.bzl", "{}")'.format(rule),
    ] + ([native.load_stmt] if native.load_stmt else []) + [
        "",
        "{}(".format(rule),
        "    name = {},".format(repr(app)),
        "    app_name = {},".format(repr(info["app"])),
        "    version = {},".format(repr(info.get("version") or rctx.attr.version)),
        "    srcs = {},".format(_starlark_list(info.get("elixir_srcs", []))),
        "    erlang_srcs = {},".format(_starlark_list(info.get("erlang_srcs", []))),
        "    leex_srcs = {},".format(_starlark_list(info.get("leex_srcs", []))),
        "    yecc_srcs = {},".format(_starlark_list(info.get("yecc_srcs", []))),
        '    hdrs = glob(["**/*.hrl"], allow_empty = True),',
        '    include_files = glob(["include/**"], allow_empty = True),',
        "    include_dirs = {},".format(repr(info.get("include_dirs", ["include"]))),
        '    data = [":files"],',
        '    priv = glob(["priv/**"], allow_empty = True),',
        "    extra_priv = {},".format(_platform_select(extra_priv, priv_by_platform)),
        "    mix_exs = {},".format(repr(info.get("mix_exs"))),
        "    app_src = {},".format(repr(info.get("app_src"))),
        "    app_spec_etf = {},".format(repr(info.get("app_spec_etf", ""))),
        "    erlc_opts_etf = {},".format(repr(info.get("erlc_opts_etf", ""))),
        "    elixirc_opts_etf = {},".format(repr(info.get("elixirc_opts_etf", ""))),
        "    deps = {},".format(_starlark_list([_dep_label(hub, d) for d in deps] + rctx.attr.extra_deps)),
        "    build_deps = {},".format(_starlark_list([_dep_label(hub, d) for d in build_deps])),
        "    optional_apps = {},".format(repr(optional)),
        "    compile_env = {},".format(_platform_select(compile_env, env_by_platform)),
        # Mix compiles a dependency in :prod whatever the project's env (its
        # `env:` option's default; inspect.exs read this mix.exs in :prod too).
        '    dep_env = "prod",',
        # Edges come from mix.lock, not from this package's mix.exs (whose
        # deps include optional/dev/test ones the lock may not carry).
        "    strict_deps = False,",
        ")",
        "",
    ]
    if native.build_append:
        lines.append(native.build_append)
    rctx.file("BUILD.bazel", "\n".join(lines))

def _hex_package_impl(rctx):
    tarball = "{}-{}.tar".format(rctx.attr.package, rctx.attr.version)
    rctx.download(
        url = [u.format(tarball = tarball) for u in rctx.attr.mirrors],
        output = "_rules_elixir/" + tarball,
        sha256 = rctx.attr.sha256,
    )
    rctx.extract("_rules_elixir/" + tarball, output = "_rules_elixir")
    rctx.extract("_rules_elixir/contents.tar.gz", output = ".")
    rctx.delete("_rules_elixir/contents.tar.gz")
    rctx.delete("_rules_elixir/" + tarball)
    _apply_patches(rctx)

    info = _inspect(rctx)
    native = _native(rctx, info)
    known = rctx.attr.known_apps

    # mix.lock says *which* deps a package has but not whether they are
    # `runtime: false` — the package's own mix.exs (evaluated in :prod, as
    # `mix deps.compile` does) does. Build-only deps (elixir_make, rustler,
    # cc_precompiler…) stay on the compile code path but out of the .app's
    # applications, so releases neither ship nor start them.
    build_only = [d["name"] for d in info.get("deps", []) if not d.get("runtime", True)]
    lock_deps = [d for d in rctx.attr.deps if d in known]
    deps = [d for d in lock_deps if d not in build_only]
    build_deps = [d for d in lock_deps if d in build_only]
    optional = [d for d in rctx.attr.optional if d in deps]
    _write_graph(rctx, lock_deps, [d for d in rctx.attr.optional if d in lock_deps])
    _write_build(rctx, info, deps, build_deps, optional, native)

    # Its content follows from the attributes alone (every download is pinned
    # by checksum), so Bazel's repo contents cache keeps one copy for every
    # workspace on the machine, and skips the inspection next time.
    return rctx.repo_metadata(reproducible = True)

hex_package = repository_rule(
    implementation = _hex_package_impl,
    attrs = {
        "hub": attr.string(mandatory = True),
        "app": attr.string(mandatory = True),
        "package": attr.string(mandatory = True),
        "version": attr.string(mandatory = True),
        "sha256": attr.string(mandatory = True),
        "build_tools": attr.string_list(doc = "The lock entry's build tools (mix, rebar3, make)."),
        "deps": attr.string_list(),
        "optional": attr.string_list(),
        "known_apps": attr.string_list(),
        "mirrors": attr.string_list(default = ["https://repo.hex.pm/tarballs/{tarball}"]),
        "source": attr.string(),
        "extra_priv": attr.label_keyed_string_dict(),
        "extra_deps": attr.string_list(),
        "build_file": attr.label(),
        "patches": attr.label_list(),
        "patch_strip": attr.int(default = 1),
        "compile_env": attr.string_dict(),
        "native": attr.string(values = NATIVE_CHOICES, doc = "elixir.override(native = ...); see native.bzl."),
        "erl": attr.label_keyed_string_dict(mandatory = True),
        "elixir_version_file": attr.label(mandatory = True),
        "_inspect": attr.label(default = "//elixir/private/hex:inspect.exs"),
    },
)

def _github_archive(url, rev):
    for prefix in ["https://github.com/", "git@github.com:", "git://github.com/"]:
        if url.startswith(prefix):
            path = url[len(prefix):]
            if path.endswith(".git"):
                path = path[:-len(".git")]
            owner, _, repo = path.partition("/")
            return "https://github.com/{}/{}/archive/{}.tar.gz".format(owner, repo, rev), "{}-{}".format(repo, rev)
    return None, None

def _git_checkout(rctx):
    """Fetches exactly the locked commit and proves it.

    mix.lock pins a git dep by full commit hash, and git's object model makes
    that hash a content address: the checked-out tree *is* the one the lock
    names, or `rev-parse` disagrees. That is the integrity guarantee Mix itself
    relies on — unlike a GitHub archive download, which has no checksum unless
    one is supplied.
    """
    rev = rctx.attr.rev
    if len(rev) != 40:
        fail(
            "rules_elixir: {} is locked to {}, not a full commit hash; run `mix deps.update {}`".format(
                rctx.attr.app,
                repr(rev),
                rctx.attr.app,
            ),
            stack_trace = False,
        )
    for cmd in [
        ["git", "init", "-q", "."],
        ["git", "fetch", "-q", "--depth", "1", rctx.attr.url, rev],
        ["git", "-c", "advice.detachedHead=false", "checkout", "-q", "FETCH_HEAD"],
    ]:
        res = rctx.execute(cmd, environment = _UNSET_GIT_ENV, timeout = 600)
        if res.return_code != 0:
            fail("rules_elixir: fetching {}@{} failed ({}): {}".format(rctx.attr.url, rev, " ".join(cmd[:2]), res.stderr), stack_trace = False)
    head = rctx.execute(["git", "rev-parse", "HEAD"], environment = _UNSET_GIT_ENV).stdout.strip()
    if head != rev:
        fail("rules_elixir: {} checked out {} but mix.lock pins {}".format(rctx.attr.url, head, rev), stack_trace = False)
    rctx.delete(".git")

def _git_package_impl(rctx):
    # A GitHub archive is faster and goes through Bazel's downloader (repository
    # cache, remote downloader) — but only with a checksum. Without one, fetch
    # the commit itself, which git verifies.
    archive, strip = _github_archive(rctx.attr.url, rctx.attr.rev)
    if archive and rctx.attr.sha256:
        rctx.download_and_extract(url = archive, stripPrefix = strip, sha256 = rctx.attr.sha256)
    else:
        _git_checkout(rctx)

    _apply_patches(rctx)
    info = _inspect(rctx)

    known = rctx.attr.known_apps

    # The converger's view (every locked prod dep, app or not) for the graph...
    graph = [d for d in info.get("deps", []) if d["name"] in known and d["prod"]]
    _write_graph(rctx, [d["name"] for d in graph], [d["name"] for d in graph if d["optional"]])

    # ...and the code-path view (only OTP applications) for the BUILD file.
    deps, build_deps, optional = [], [], []
    for d in graph:
        name = d["name"]
        if not d["app"]:
            continue
        if d["runtime"]:
            deps.append(name)
        else:
            build_deps.append(name)
        if d["optional"]:
            optional.append(name)
    _write_build(rctx, info, deps, build_deps, optional, _native(rctx, info))

    # Pinned to a full commit hash (checked above) or an archive checksum.
    return rctx.repo_metadata(reproducible = True)

git_package = repository_rule(
    implementation = _git_package_impl,
    attrs = {
        "hub": attr.string(mandatory = True),
        "app": attr.string(mandatory = True),
        "url": attr.string(mandatory = True),
        "rev": attr.string(mandatory = True),
        "sha256": attr.string(doc = "GitHub archive checksum (elixir.override(sha256 = ...)); without it the commit is fetched with git and verified."),
        "version": attr.string(default = "0.0.0"),
        "known_apps": attr.string_list(),
        "source": attr.string(),
        "extra_priv": attr.label_keyed_string_dict(),
        "extra_deps": attr.string_list(),
        "build_file": attr.label(),
        "patches": attr.label_list(),
        "patch_strip": attr.int(default = 1),
        "compile_env": attr.string_dict(),
        "native": attr.string(values = NATIVE_CHOICES, doc = "elixir.override(native = ...); see native.bzl."),
        "erl": attr.label_keyed_string_dict(mandatory = True),
        "elixir_version_file": attr.label(mandatory = True),
        "_inspect": attr.label(default = "//elixir/private/hex:inspect.exs"),
    },
)

def _write_mix_bzl(rctx):
    """mix.bzl: what the project's mix.exs and .formatter.exs declare, per Mix env."""
    mix_exs = rctx.attr.mix_exs

    # rctx.read watches the file, so editing mix.exs re-runs this repo alone.
    # A copy is evaluated: were it to read another file (which Bazel couldn't
    # know to watch), it fails here instead of going stale.
    rctx.file("_rules_elixir/project/mix.exs", rctx.read(mix_exs))
    args = [rctx.path(rctx.attr._mix_deps), rctx.path("_rules_elixir/project/mix.exs"), rctx.path("_rules_elixir/project.json")]

    # The .formatter.exs beside it, for mix_project's format test. Watched
    # even while missing, so creating one re-runs this repo too.
    formatter = rctx.path(mix_exs).dirname.get_child(".formatter.exs")
    rctx.watch(formatter)
    if formatter.exists:
        rctx.file("_rules_elixir/project/.formatter.exs", rctx.read(formatter))
        args.append(rctx.path("_rules_elixir/project/.formatter.exs"))

    _run_script(rctx, rctx.attr._project, args, "evaluating {}".format(mix_exs))
    rctx.file("mix.bzl", render_mix_bzl(mix_exs, json.decode(rctx.read(args[2])), rctx.attr.apps))

def _hub_impl(rctx):
    if rctx.attr.mix_exs:
        _write_mix_bzl(rctx)

    lines = [
        "# Generated by rules_elixir from {}.".format(rctx.attr.lockfile),
        'package(default_visibility = ["//visibility:public"])',
        "",
    ]
    for app in sorted(rctx.attr.apps):
        lines.append('alias(name = "{a}", actual = "@{h}__{a}//:{a}")'.format(a = app, h = rctx.attr.hub))
        lines.append('alias(name = "{a}.files", actual = "@{h}__{a}//:files")'.format(a = app, h = rctx.attr.hub))

    # The lock's resolved dependency graph, one rules_elixir.json per package
    # (mix_lock_test walks it the way Mix's converger walks deps/).
    lines.append("")
    lines.append("filegroup(")
    lines.append('    name = "graph",')
    lines.append("    srcs = [")
    for app in sorted(rctx.attr.apps):
        lines.append('        "@{h}__{a}//:rules_elixir.json",'.format(a = app, h = rctx.attr.hub))
    lines.append("    ],")
    lines.append(")")
    rctx.file("BUILD.bazel", "\n".join(lines) + "\n")
    rctx.file("defs.bzl", "PACKAGES = {}\n".format(repr({a: v for a, v in sorted(rctx.attr.apps.items())})))

def _deps_hub_impl(rctx):
    hubs = sorted(rctx.attr.hubs)
    lines = [
        "# Generated by rules_elixir: every package of every mix.lock, resolved",
        "# against the hub selected by @rules_elixir//elixir/settings:hub (the",
        "# root's lock, as Mix resolves path deps). See //elixir/settings:hub.",
        'package(default_visibility = ["//visibility:public"])',
        "",
    ]
    for hub in hubs:
        lines.append('config_setting(name = "hub_{h}", flag_values = {{"@rules_elixir//elixir/settings:hub": "{h}"}})'.format(h = hub))
    lines.append("")

    by_app = {}
    for hub in hubs:
        for app in rctx.attr.hubs[hub]:
            by_app.setdefault(app, []).append(hub)

    for app in sorted(by_app):
        owners = by_app[app]
        sel = {":hub_" + h: "@{}//:{}".format(h, app) for h in owners}
        sel["//conditions:default"] = "@{}//:{}".format(owners[0], app)
        lines.append("alias(name = {}, actual = select({}))".format(repr(app), repr(sel)))
    rctx.file("BUILD.bazel", "\n".join(lines) + "\n")

deps_hub = repository_rule(
    implementation = _deps_hub_impl,
    attrs = {"hubs": attr.string_list_dict(doc = "hub → apps it provides")},
)

hex_hub = repository_rule(
    implementation = _hub_impl,
    attrs = {
        "hub": attr.string(mandatory = True),
        "lockfile": attr.string(),
        "apps": attr.string_dict(doc = "app → version (or git rev)"),
        "mix_exs": attr.label(doc = "The lock's mix.exs; its deps become mix.bzl."),
        "erl": attr.label_keyed_string_dict(mandatory = True),
        "elixir_version_file": attr.label(mandatory = True),
        "_project": attr.label(default = "//elixir/private/hex:project.exs"),
        "_mix_deps": attr.label(default = "//elixir/private/driver:mix_deps.ex"),
    },
)
