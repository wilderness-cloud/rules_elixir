"""Built-in native-code recipes for well-known Hex packages.

A Hex package with a NIF builds its native half with a Mix compiler (elixir_make
running make, rustler running cargo) or downloads a precompiled artifact at
compile time (rustler_precompiled, elixir_make + cc_precompiler). None of that
can happen inside a Bazel action: there is no network, and make/cargo would
use the host toolchain behind Bazel's back. A recipe says how Bazel provides
the native half instead:

  build      — BUILD content appended to the package repo (cc rules against
               @elixir_toolchains//:erts_headers) plus which of its targets
               land in priv/ (`priv`).
  rustler_precompiled
             — the package's own checksum-<Module>.exs pins every artifact;
               the repo downloads the declared platforms' (by those checksums)
               into a cache dir and compile_env points RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH
               at it. rustler_precompiled then verifies and unpacks it into
               priv/native itself, exactly as it would online.
  make_precompiled
             — cc_precompiler artifacts (pinned by the package's checksum.exs)
               unpacked straight into priv/.

A root-module elixir.override(...) for the same app replaces the recipe.
"""

_ARGON2_BUILD = """
load("@rules_cc//cc:cc_binary.bzl", "cc_binary")
load("@rules_cc//cc:cc_library.bzl", "cc_library")

cc_library(
    name = "argon2_ref",
    srcs = [
        "argon2/src/argon2.c",
        "argon2/src/blake2/blake2b.c",
        "argon2/src/core.c",
        "argon2/src/encoding.c",
        "argon2/src/ref.c",
        "argon2/src/thread.c",
    ],
    hdrs = glob(["argon2/include/*.h", "argon2/src/**/*.h"]),
    copts = ["-O3", "-pthread", "-fPIC", "-w"],
    includes = ["argon2/include", "argon2/src"],
    linkstatic = True,
)

cc_binary(
    name = "argon2_nif.so",
    srcs = ["c_src/argon2_nif.c"],
    copts = ["-O3", "-pthread", "-fvisibility=hidden"],
    linkopts = ["-pthread"],
    linkshared = True,
    deps = [
        ":argon2_ref",
        "@elixir_toolchains//:erts_headers",
    ],
)
"""

# exqlite vendors the SQLite amalgamation; build it with the flags of exqlite's
# own Makefile (non-system-sqlite branch) rather than fetch a prebuilt.
_EXQLITE_BUILD = """
load("@rules_cc//cc:cc_binary.bzl", "cc_binary")

cc_binary(
    name = "sqlite3_nif.so",
    srcs = [
        "c_src/sqlite3.c",
        "c_src/sqlite3.h",
        "c_src/sqlite3ext.h",
        "c_src/sqlite3_nif.c",
    ],
    copts = [
        "-O2",
        "-fvisibility=hidden",
        "-w",
        "-DNDEBUG=1",
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_USE_URI=1",
        "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS=1",
        "-DSQLITE_DQS=0",
        "-DHAVE_USLEEP=1",
        "-DALLOW_COVERING_INDEX_SCAN=1",
        "-DENABLE_FTS3_PARENTHESIS=1",
        "-DENABLE_LOAD_EXTENSION=1",
        "-DENABLE_SOUNDEX=1",
        "-DENABLE_STAT4=1",
        "-DENABLE_UPDATE_DELETE_LIMIT=1",
        "-DSQLITE_ENABLE_FTS3=1",
        "-DSQLITE_ENABLE_FTS4=1",
        "-DSQLITE_ENABLE_FTS5=1",
        "-DSQLITE_ENABLE_GEOPOLY=1",
        "-DSQLITE_ENABLE_MATH_FUNCTIONS=1",
        "-DSQLITE_ENABLE_RBU=1",
        "-DSQLITE_ENABLE_RTREE=1",
        "-DSQLITE_OMIT_DEPRECATED=1",
        "-DSQLITE_ENABLE_DBSTAT_VTAB=1",
    ],
    includes = ["c_src"],  # sqlite3_nif.c has #include <sqlite3.h>
    linkopts = ["-lm", "-lpthread"],
    linkshared = True,
    deps = ["@elixir_toolchains//:erts_headers"],
)
"""

RECIPES = {
    "exqlite": struct(
        build = _EXQLITE_BUILD,
        priv = {":sqlite3_nif.so": "sqlite3_nif.so"},
    ),
    "argon2_elixir": struct(
        build = _ARGON2_BUILD,
        priv = {":argon2_nif.so": "argon2_nif.so"},
    ),
    "ex_secp256k1": struct(
        rustler_precompiled = struct(
            checksum_file = "checksum-Elixir.ExSecp256k1.Impl.exs",
            url = "https://github.com/ayrat555/ex_secp256k1/releases/download/v{version}/{file}",
        ),
    ),
    "lazy_html": struct(
        make_precompiled = struct(
            checksum_file = "checksum.exs",
            url = "https://github.com/dashbitco/lazy_html/releases/download/v{version}/{file}",
        ),
    ),
}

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

def parse_checksum_file(content):
    """Parses a checksum-*.exs map: {"file.tar.gz" => "sha256:<hex>", ...}."""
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
