"""Native code in Hex and git packages: the shapes Bazel provides it in.

A package with a NIF builds its native half with a Mix compiler (elixir_make
running make, rustler running cargo), or downloads a precompiled one while it
compiles (cc_precompiler, rustler_precompiled). Neither can happen inside a
Bazel action: there is no network, and make or cargo would use the host's
tools behind Bazel's back. So inspect.exs reads what the package declares, and
Bazel provides the native half in one of these shapes:

  precompiled — the default, when the package publishes it (as Mix does)
    make     elixir_make + cc_precompiler: the target platform's artifact,
             pinned by the package's own checksum.exs, from its
             make_precompiler_url, unpacked into priv/.
    rustler  rustler_precompiled: likewise pinned by checksum-<Module>.exs,
             from the `use RustlerPrecompiled` base_url (or the package's
             GitHub releases). rustler_precompiled verifies and unpacks it
             at compile time, exactly as it would online.

             Each platform's artifacts are a repository of their own
             (nif_repo_name), which the package's BUILD selects by target
             platform, so a build fetches only those of the platforms it
             builds for. The package's repository plans them
             (precompiled_plans, from the checksum files it ships); the
             platform's repository downloads what the plan names, and its
             nif_precompiled (nif_precompiled.bzl) hands that to the
             package's elixir_app.
  source
    make     elixir_make: the package's own Makefile, run by nif_make (nif.bzl)
             with Bazel's C toolchain, its priv/ output added to the app's.

Anything else (cargo for a rustler package that publishes nothing, rebar3
port hooks) fails at fetch time, naming the package. `elixir.override(native
= ...)` chooses: "precompiled" or "source" to insist on one, "skip" to provide
none (the workspace's build_file or extra_priv also replaces all of this).
"""

# Target platform → the triple each precompiler names its artifacts with.
RUSTLER_TRIPLES = {
    "linux_amd64": "x86_64-unknown-linux-gnu",
    "linux_arm64": "aarch64-unknown-linux-gnu",
    "macos_amd64": "x86_64-apple-darwin",
    "macos_arm64": "aarch64-apple-darwin",
}

MAKE_TRIPLES = {
    "linux_amd64": "x86_64-linux-gnu",
    "linux_arm64": "aarch64-linux-gnu",
    "macos_amd64": "x86_64-apple-darwin",
    "macos_arm64": "aarch64-apple-darwin",
}

NATIVE_CHOICES = ["", "precompiled", "source", "skip"]

# A package that depends on one of these may build or publish a NIF, so the
# extension declares its per-platform NIF repositories. Declaring costs
# nothing: a repository nothing selects is never fetched. A git dep's lock
# entry lists no deps, so every git dep gets them.
NIF_TOOLS = ["cc_precompiler", "elixir_make", "rustler", "rustler_precompiled"]

def nif_repo_name(hub, app, plat):
    """The repository holding `app`'s precompiled NIF for `plat`.

    Args:
        hub: the lock's hub name.
        app: the package's app name.
        plat: the rules_elixir platform (linux_arm64, ...).

    Returns:
        The repository's name, a sibling of the package's `<hub>__<app>`.
    """
    return "{}__{}__nif_{}".format(hub, app, plat)

def nif_version(name):
    """The (major, minor) of an artifact name's -nif-X.Y- segment, or (0, 0).

    cc_precompiler names an artifact <filename>-nif-<X.Y>-<triple>-<version>.tar.gz,
    and <filename> may hold "nif" itself (foo_nif-nif-2.17-...). So only a
    whole "-"-separated "nif" counts, followed by a whole "<digits>.<digits>".

    Args:
        name: an artifact's file name, or "nif-" + a version.

    Returns:
        (major, minor) as ints.
    """
    segments = name.split("-")
    for i in range(len(segments) - 1):
        if segments[i] != "nif":
            continue
        parts = segments[i + 1].split(".")
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            return (int(parts[0]), int(parts[1]))
    return (0, 0)

def _make_artifact(art, sums, plat, otp_nif):
    """cc_precompiler's artifact for `plat`, or None."""
    triple = MAKE_TRIPLES[plat]

    # As elixir_make picks: the highest NIF version listed (by number, 2.17
    # over 2.9) that the toolchain's OTP loads.
    candidates = sorted(
        sorted([f for f in sums if "-" + triple + "-" in f and nif_version(f) <= otp_nif]),
        key = nif_version,
    )
    if not candidates:
        return None
    f = candidates[-1]
    url = art["url"]
    return {
        "file": f,
        "url": url.replace("@{artefact_filename}", f) if "@{artefact_filename}" in url else url.rstrip("/") + "/" + f,
        "sha256": sums[f],
    }

def precompiled_plans(arts, checksums, version, otp_nif, platforms):
    """What each target platform's NIF repository fetches.

    Args:
        arts: native_plan's precompiled artifact sets (each with a "base_url",
            for rustler).
        checksums: {checksum file named by `arts`: its text}.
        version: the package's version, for rustler's base_url.
        otp_nif: (major, minor), the NIF version the toolchain's OTP loads.
        platforms: the platforms elixir.toolchain declares.

    Returns:
        (plans, missing): {platform: {"make": artifact (cc_precompiler's, if
        any), "rustler": [artifact, ...], "env": rustler_precompiled's
        cross-compile variables}} for the platforms every set publishes
        something for, each artifact a {"file", "url", "sha256"}; and
        {platform: what was looked for} for the others.
    """
    plans = {}
    missing = {}
    for plat in platforms:
        plan = {"rustler": [], "env": {}}
        for art in arts:
            if art["kind"] != "rustler":
                found = _make_artifact(art, parse_checksum_file(checksums[art["checksum_file"]]), plat, otp_nif)
                if found:
                    plan["make"] = found
                else:
                    missing[plat] = "{}, NIF {}.{} or older".format(MAKE_TRIPLES[plat], otp_nif[0], otp_nif[1])
                continue

            # Every NIF version it publishes for the triple: rustler_precompiled
            # picks one while the package compiles.
            triple = RUSTLER_TRIPLES[plat]
            base_url = art["base_url"].replace("{version}", version).rstrip("/")
            for checksum_file in art["checksum_files"]:
                sums = parse_checksum_file(checksums[checksum_file])
                files = sorted([f for f in sums if "-" + triple + "." in f])
                if not files:
                    missing[plat] = triple
                plan["rustler"].extend([{"file": f, "url": base_url + "/" + f, "sha256": sums[f]} for f in files])

            # rustler_precompiled's cross-compile override (the Nerves vars):
            # pick the target's artifact, not the build host's. Darwin triples
            # have no ABI part, and nothing can unset a Linux host's, so macOS
            # targets have to be built on a Mac.
            plan["env"] = dict(zip(["TARGET_ARCH", "TARGET_VENDOR", "TARGET_OS", "TARGET_ABI"], triple.split("-")))
        if plat not in missing:
            plans[plat] = plan
    return plans, missing

def nif_precompiled_build(app, plat, plan):
    """The BUILD file of `app`'s NIF repository for `plat`.

    Args:
        app: the package's app name.
        plat: the rules_elixir platform.
        plan: its entry of precompiled_plans, or {} if there is none.

    Returns:
        The BUILD file's content: a nif_precompiled named "nif" over what the
        repository downloaded, priv/ (cc_precompiler's artifact, unpacked)
        and _rustler_precompiled/ (rustler_precompiled's, as published).
    """
    if not plan:
        return "# rules_elixir: {} has no precompiled NIF for {}, and nothing selects this repository.\n".format(app, plat)
    return """\
# Generated by rules_elixir: {app}'s precompiled NIF for {plat}. {app}'s own
# BUILD selects it when building for {plat}, so no other build fetches it.
load({bzl}, "nif_precompiled")

nif_precompiled(
    name = "nif",
    priv = glob(["priv/**"], allow_empty = True),
    rustler_cache = glob(["_rustler_precompiled/*"], allow_empty = True),
    env = {env},
    visibility = ["//visibility:public"],
)
""".format(
        app = app,
        plat = plat,
        env = repr(plan.get("env", {})),
        # Canonical, so it names this module whatever a user calls it.
        bzl = repr(str(Label("//elixir/private:nif_precompiled.bzl"))),
    )

_ESCAPE = (
    "Give it a build_file or extra_priv with elixir.override(app = \"{app}\", ...), " +
    "or native = \"skip\" if nothing loads its NIF."
)

_UNSUPPORTED = {
    "cargo": "{app} builds a Rust NIF with cargo and publishes no precompiled one, which rules_elixir can't build yet.",
    "rebar3": "{app} builds with rebar3 hooks or the port compiler (port_specs, pc, compile pre_hooks/post_hooks), which rules_elixir can't run.",
}

def _plan_error(app, msg, escape = True):
    msg = "rules_elixir: " + msg.format(app = app)
    if escape:
        msg += " " + _ESCAPE.format(app = app)
    return struct(precompiled = [], make = None, fallback = None, error = msg)

def _makefile(source):
    """`source` if it's a Makefile rules_elixir can run, else None."""
    if source and source.get("kind") == "make" and source.get("env_resolved") != False:
        return source
    return None

def native_plan(app, declared, prefer):
    """Which shape provides a package's native half.

    Args:
        app: the package's app name, for messages.
        declared: inspect.exs's "native": None, or a dict with "precompiled"
            (a list of artifact sets) and "source" (how it builds otherwise,
            or None).
        prefer: elixir.override's native: "" (precompiled when published,
            else source), "precompiled", "source" or "skip".

    Returns:
        struct(precompiled, make, fallback, error): the precompiled artifact
        sets to fetch, or the elixir_make spec to run, or why neither works.
        `fallback` is the Makefile to run for a platform the precompiled sets
        don't cover, if the package has one. All empty when there is nothing
        to provide.
    """
    nothing = struct(precompiled = [], make = None, fallback = None, error = None)
    if prefer not in NATIVE_CHOICES:
        return _plan_error(app, "elixir.override(native = {}) on {{app}}: use one of {}".format(repr(prefer), NATIVE_CHOICES[1:]), escape = False)
    if prefer == "skip":
        return nothing
    if not declared:
        if prefer:
            return _plan_error(app, "elixir.override(native = {}) on {{app}}, which builds no native code".format(repr(prefer)), escape = False)
        return nothing

    precompiled = declared.get("precompiled") or []
    source = declared.get("source")
    kind = source.get("kind") if source else None

    if precompiled and prefer != "source":
        return struct(precompiled = precompiled, make = None, fallback = _makefile(source), error = None)
    if prefer == "precompiled":
        return _plan_error(app, "{app} publishes no precompiled NIF for rules_elixir to fetch.")
    if kind == "make":
        if not _makefile(source):
            return _plan_error(app, "{app}'s make_env calls into its dependencies, so rules_elixir can't evaluate it to run its Makefile.")
        return struct(precompiled = [], make = source, fallback = None, error = None)
    if not source:
        return _plan_error(app, "{app} has no source build rules_elixir knows; it only publishes precompiled NIFs.")
    return _plan_error(app, _UNSUPPORTED.get(kind, "{app} builds native code with " + str(kind) + ", which rules_elixir can't run."))

def nif_make_build(source):
    """BUILD content that runs a package's Makefile (see nif.bzl).

    Args:
        source: inspect.exs's elixir_make spec (makefile, targets, cwd, env).

    Returns:
        (load statement, BUILD body, extra_priv entry).
    """
    body = """\
# The package's own Makefile, as elixir_make would run it, with Bazel's C
# toolchain. Its priv/ output joins the app's.
nif_make(
    name = "native",
    srcs = [":files"],
    makefile = {makefile},
    targets = {targets},
    cwd = {cwd},
    env = {env},
    erts_headers = "@elixir_toolchains//:erts_headers",
    ei = "@elixir_toolchains//:ei",
    make = "@elixir_toolchains//:make",
)
""".format(
        makefile = repr(source.get("makefile") or "Makefile"),
        targets = repr(source.get("targets") or []),
        cwd = repr(source.get("cwd") or "."),
        env = repr(source.get("env") or {}),
    )
    return 'load({}, "nif_make")'.format(repr(str(Label("//elixir/private:nif.bzl")))), body, {":native": "."}

def missing_nif_build(app, plat, what):
    """BUILD content for a platform `app` provides no NIF for.

    The package's BUILD has a branch for every platform the toolchain
    declares, but a package that skips one (say, Intel Macs) should only
    fail builds *for* it.

    Args:
        app: the package's app name.
        plat: the rules_elixir platform (linux_arm64, ...).
        what: what was looked for, for the message (a triple, NIF version).

    Returns:
        (label of a target that fails when built, saying why; BUILD body).
    """
    name = "no_nif_" + plat
    msg = ("rules_elixir: {app} publishes no precompiled NIF for {plat} ({what}) and has no " +
           "Makefile rules_elixir can run. Build for another platform, or give it a build_file " +
           "or extra_priv with elixir.override(app = \"{app}\", ...).").format(app = app, plat = plat, what = what)
    body = """\
# {app} has no NIF for {plat}: building for it fails here, saying so.
genrule(
    name = {name},
    outs = [{out}],
    cmd = {cmd},
)
""".format(
        app = app,
        plat = plat,
        name = repr(name),
        out = repr(name + ".txt"),
        cmd = repr("echo '" + msg.replace("'", "'\\''").replace("$", "$$") + "' >&2; exit 1"),
    )
    return ":" + name, body

def parse_checksum_file(content):
    """Parses a checksum-*.exs map: {"file.tar.gz" => "sha256:<hex>", ...}.

    Args:
        content: the file's text.

    Returns:
        {file name: sha256 hex}.
    """
    out = {}
    for line in content.splitlines():
        line = line.strip()
        if not line.startswith("\"") or "=>" not in line:
            continue
        name, _, value = line.partition("=>")
        name = name.strip().strip("\"")
        value = value.strip().rstrip(",").strip("\"")
        if value.startswith("sha256:"):
            out[name] = value[len("sha256:"):]
    return out
