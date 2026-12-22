"""Native code in Hex and git packages: the shapes Bazel provides it in.

A package with a NIF builds its native half with a Mix compiler (elixir_make
running make, rustler running cargo), or downloads a precompiled one while it
compiles (cc_precompiler, rustler_precompiled). Neither can happen inside a
Bazel action: there is no network, and make or cargo would use the host's
tools behind Bazel's back. So inspect.exs reads what the package declares, and
Bazel provides the native half in one of these shapes:

  precompiled — the default, when the package publishes it (as Mix does)
    make     elixir_make + cc_precompiler: each target platform's artifact,
             pinned by the package's own checksum.exs, from its
             make_precompiler_url, unpacked into priv/.
    rustler  rustler_precompiled: likewise pinned by checksum-<Module>.exs,
             from the `use RustlerPrecompiled` base_url (or the package's
             GitHub releases). rustler_precompiled verifies and unpacks it
             at compile time, exactly as it would online.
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
    return struct(precompiled = [], make = None, error = msg)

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
        struct(precompiled, make, error): the precompiled artifact sets to
        fetch, or the elixir_make spec to run, or why neither works. All empty
        when there is nothing to provide.
    """
    nothing = struct(precompiled = [], make = None, error = None)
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
        return struct(precompiled = precompiled, make = None, error = None)
    if prefer == "precompiled":
        return _plan_error(app, "{app} publishes no precompiled NIF for rules_elixir to fetch.")
    if kind == "make":
        if source.get("env_resolved") == False:
            return _plan_error(app, "{app}'s make_env calls into its dependencies, so rules_elixir can't evaluate it to run its Makefile.")
        return struct(precompiled = [], make = source, error = None)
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
    return 'load("@rules_elixir//elixir/private:nif.bzl", "nif_make")', body, {":native": "."}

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
