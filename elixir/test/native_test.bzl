"""Unit tests for native.bzl: which shape provides a package's NIF."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load(
    "//elixir/private/hex:native.bzl",
    "missing_nif_build",
    "native_plan",
    "nif_make_build",
    "nif_precompiled_build",
    "nif_repo_name",
    "nif_version",
    "precompiled_plans",
)

# What inspect.exs reports, as in examples/nifs.
_PRECOMPILED = {"kind": "make", "url": "https://example.com/v1/@{artefact_filename}", "checksum_file": "checksum.exs"}
_MAKE = {"kind": "make", "makefile": "Makefile", "targets": ["all"], "cwd": ".", "env": {}, "env_resolved": True}
_EXQLITE = {"precompiled": [_PRECOMPILED], "source": _MAKE}
_ARGON2 = {"precompiled": [], "source": _MAKE}

def _defaults_test(ctx):
    env = unittest.begin(ctx)

    # Published artifacts win, as Mix fetches them by default, with the
    # Makefile kept for platforms they don't cover...
    plan = native_plan("exqlite", _EXQLITE, "")
    asserts.equals(env, [_PRECOMPILED], plan.precompiled)
    asserts.equals(env, None, plan.make)
    asserts.equals(env, _MAKE, plan.fallback)
    asserts.equals(env, None, plan.error)

    # ...unless it can't run: then those platforms fail when built.
    plan = native_plan("lazy_html", {"precompiled": [_PRECOMPILED], "source": dict(_MAKE, env_resolved = False)}, "")
    asserts.equals(env, ([_PRECOMPILED], None, None), (plan.precompiled, plan.fallback, plan.error))
    plan = native_plan("ex_secp256k1", {"precompiled": [{"kind": "rustler"}], "source": {"kind": "cargo"}}, "")
    asserts.equals(env, None, plan.fallback)

    # ...and the Makefile runs when there are none.
    plan = native_plan("argon2_elixir", _ARGON2, "")
    asserts.equals(env, [], plan.precompiled)
    asserts.equals(env, _MAKE, plan.make)

    # No native code, nothing to provide.
    plan = native_plan("jason", None, "")
    asserts.equals(env, ([], None, None), (plan.precompiled, plan.make, plan.error))
    return unittest.end(env)

defaults_test = unittest.make(_defaults_test)

def _overrides_test(ctx):
    env = unittest.begin(ctx)
    plan = native_plan("exqlite", _EXQLITE, "source")
    asserts.equals(env, ([], _MAKE), (plan.precompiled, plan.make))

    plan = native_plan("exqlite", _EXQLITE, "skip")
    asserts.equals(env, ([], None, None), (plan.precompiled, plan.make, plan.error))

    plan = native_plan("argon2_elixir", _ARGON2, "precompiled")
    asserts.true(env, "argon2_elixir publishes no precompiled NIF" in plan.error, plan.error)

    # A typo'd or pointless override says so.
    plan = native_plan("jason", None, "source")
    asserts.true(env, "jason, which builds no native code" in plan.error, plan.error)
    plan = native_plan("exqlite", _EXQLITE, "sources")
    asserts.true(env, "use one of" in plan.error, plan.error)
    return unittest.end(env)

overrides_test = unittest.make(_overrides_test)

def _unsupported_test(ctx):
    env = unittest.begin(ctx)

    # Each names the package and the escape hatches.
    for app, native, says in [
        ("rusty", {"precompiled": [], "source": {"kind": "cargo"}}, "Rust NIF with cargo"),
        ("eleveldb", {"precompiled": [], "source": {"kind": "rebar3"}}, "rebar3 hooks"),
        ("lazy_html", {"precompiled": [], "source": dict(_MAKE, env = None, env_resolved = False)}, "make_env calls into its dependencies"),
    ]:
        plan = native_plan(app, native, "")
        asserts.true(env, plan.error != None, app)
        asserts.true(env, says in plan.error, plan.error)
        asserts.true(env, "elixir.override(app = \"{}\"".format(app) in plan.error, plan.error)
        asserts.true(env, "native = \"skip\"" in plan.error, plan.error)

    # Only precompiled, and the source build insisted on.
    plan = native_plan("ex_secp256k1", {"precompiled": [{"kind": "rustler"}], "source": None}, "source")
    asserts.true(env, "only publishes precompiled NIFs" in plan.error, plan.error)
    return unittest.end(env)

unsupported_test = unittest.make(_unsupported_test)

def _nif_make_build_test(ctx):
    env = unittest.begin(ctx)
    load_stmt, body, priv = nif_make_build(dict(_MAKE, cwd = "c_src", env = {"A": "1"}))

    # Canonical (@@...), so it names this module whatever its user calls it.
    asserts.equals(env, 'load("{}", "nif_make")'.format(Label("//elixir/private:nif.bzl")), load_stmt)
    asserts.true(env, load_stmt.startswith('load("@@'), load_stmt)
    asserts.equals(env, {":native": "."}, priv)
    for want in [
        'name = "native",',
        'makefile = "Makefile",',
        'targets = ["all"],',
        'cwd = "c_src",',
        'env = {"A": "1"},',
        'erts_headers = "@elixir_toolchains//:erts_headers",',
        'ei = "@elixir_toolchains//:ei",',
        'make = "@elixir_toolchains//:make",',
    ]:
        asserts.true(env, want in body, "missing {} in:\n{}".format(want, body))
    return unittest.end(env)

nif_make_build_test = unittest.make(_nif_make_build_test)

def _missing_nif_build_test(ctx):
    env = unittest.begin(ctx)
    label, body = missing_nif_build("vix", "macos_amd64", "x86_64-apple-darwin, NIF 2.17 or older")
    asserts.equals(env, ":no_nif_macos_amd64", label)
    for want in [
        'name = "no_nif_macos_amd64",',
        "vix publishes no precompiled NIF for macos_amd64 (x86_64-apple-darwin, NIF 2.17 or older)",
        'elixir.override(app = \\"vix\\", ...)',
        "exit 1",
    ]:
        asserts.true(env, want in body, "missing {} in:\n{}".format(want, body))
    return unittest.end(env)

missing_nif_build_test = unittest.make(_missing_nif_build_test)

_PLATFORMS = ["linux_amd64", "linux_arm64", "macos_amd64", "macos_arm64"]

# A cc_precompiler checksum.exs, cut down: no Intel Mac build, and NIF
# versions either side of 2.17 (2.9 sorts after 2.17 as a string).
_LAZY_HTML_SUMS = """\
%{
  "lazy_html-nif-2.16-aarch64-linux-gnu-0.1.17.tar.gz" => "sha256:a16",
  "lazy_html-nif-2.17-aarch64-linux-gnu-0.1.17.tar.gz" => "sha256:a17",
  "lazy_html-nif-2.9-x86_64-linux-gnu-0.1.17.tar.gz" => "sha256:x09",
  "lazy_html-nif-2.17-x86_64-linux-gnu-0.1.17.tar.gz" => "sha256:x17",
  "lazy_html-nif-2.18-x86_64-linux-gnu-0.1.17.tar.gz" => "sha256:x18",
  "lazy_html-nif-2.17-aarch64-apple-darwin-0.1.17.tar.gz" => "sha256:m17",
}
"""

def _precompiled_make_test(ctx):
    env = unittest.begin(ctx)
    art = dict(_PRECOMPILED, url = "https://example.com/v0.1.17/@{artefact_filename}")
    plans, missing = precompiled_plans([art], {"checksum.exs": _LAZY_HTML_SUMS}, "0.1.17", (2, 17), _PLATFORMS)

    # One artifact per platform: the highest NIF version OTP 2.17 loads.
    asserts.equals(env, ["linux_amd64", "linux_arm64", "macos_arm64"], sorted(plans.keys()))
    asserts.equals(env, {
        "file": "lazy_html-nif-2.17-x86_64-linux-gnu-0.1.17.tar.gz",
        "url": "https://example.com/v0.1.17/lazy_html-nif-2.17-x86_64-linux-gnu-0.1.17.tar.gz",
        "sha256": "x17",
    }, plans["linux_amd64"]["make"])
    asserts.equals(env, "a17", plans["linux_arm64"]["make"]["sha256"])
    asserts.equals(env, "m17", plans["macos_arm64"]["make"]["sha256"])
    asserts.equals(env, ([], {}), (plans["linux_amd64"]["rustler"], plans["linux_amd64"]["env"]))

    # The platform it skips is left to the fallback.
    asserts.equals(env, {"macos_amd64": "x86_64-apple-darwin, NIF 2.17 or older"}, missing)

    # An OTP older than any build: nothing anywhere.
    plans, missing = precompiled_plans([art], {"checksum.exs": _LAZY_HTML_SUMS}, "0.1.17", (2, 8), _PLATFORMS)
    asserts.equals(env, ({}, _PLATFORMS), (plans, sorted(missing.keys())))

    # A make_precompiler_url without the placeholder is a directory.
    art = dict(_PRECOMPILED, url = "https://example.com/releases/")
    plans, _ = precompiled_plans([art], {"checksum.exs": _LAZY_HTML_SUMS}, "0.1.17", (2, 17), ["macos_arm64"])
    asserts.equals(
        env,
        "https://example.com/releases/lazy_html-nif-2.17-aarch64-apple-darwin-0.1.17.tar.gz",
        plans["macos_arm64"]["make"]["url"],
    )
    return unittest.end(env)

precompiled_make_test = unittest.make(_precompiled_make_test)

def _precompiled_rustler_test(ctx):
    env = unittest.begin(ctx)
    sums = """\
%{
  "libex_secp256k1-v0.8.0-nif-2.15-aarch64-apple-darwin.so.tar.gz" => "sha256:m15",
  "libex_secp256k1-v0.8.0-nif-2.16-x86_64-unknown-linux-gnu.so.tar.gz" => "sha256:l16",
  "libex_secp256k1-v0.8.0-nif-2.15-x86_64-unknown-linux-gnu.so.tar.gz" => "sha256:l15",
}
"""
    art = {
        "kind": "rustler",
        "checksum_files": ["checksum-Elixir.ExSecp256k1.Impl.exs"],
        "base_url": "https://github.com/omgnetwork/ex_secp256k1/releases/download/v{version}/",
    }
    plans, missing = precompiled_plans(
        [art],
        {"checksum-Elixir.ExSecp256k1.Impl.exs": sums},
        "0.8.0",
        (2, 17),
        ["linux_amd64", "linux_arm64", "macos_arm64"],
    )

    # Every NIF version for the triple (rustler_precompiled picks one as it
    # compiles), and the variables that make it pick the target's.
    linux = plans["linux_amd64"]
    asserts.equals(env, ["l15", "l16"], [a["sha256"] for a in linux["rustler"]])
    asserts.equals(
        env,
        "https://github.com/omgnetwork/ex_secp256k1/releases/download/v0.8.0/libex_secp256k1-v0.8.0-nif-2.15-x86_64-unknown-linux-gnu.so.tar.gz",
        linux["rustler"][0]["url"],
    )
    asserts.equals(env, {"TARGET_ARCH": "x86_64", "TARGET_VENDOR": "unknown", "TARGET_OS": "linux", "TARGET_ABI": "gnu"}, linux["env"])
    asserts.equals(env, None, linux.get("make"))

    # A Darwin triple has no ABI.
    asserts.equals(env, {"TARGET_ARCH": "aarch64", "TARGET_VENDOR": "apple", "TARGET_OS": "darwin"}, plans["macos_arm64"]["env"])
    asserts.equals(env, {"linux_arm64": "aarch64-unknown-linux-gnu"}, missing)
    return unittest.end(env)

precompiled_rustler_test = unittest.make(_precompiled_rustler_test)

def _nif_repo_test(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "shop_deps__exqlite__nif_linux_arm64", nif_repo_name("shop_deps", "exqlite", "linux_arm64"))

    body = nif_precompiled_build("ex_secp256k1", "linux_amd64", {"rustler": [], "env": {"TARGET_ARCH": "x86_64"}})
    for want in [
        'load("{}", "nif_precompiled")'.format(Label("//elixir/private:nif_precompiled.bzl")),
        'name = "nif",',
        'priv = glob(["priv/**"], allow_empty = True),',
        'rustler_cache = glob(["_rustler_precompiled/*"], allow_empty = True),',
        'env = {"TARGET_ARCH": "x86_64"},',
        'visibility = ["//visibility:public"],',
    ]:
        asserts.true(env, want in body, "missing {} in:\n{}".format(want, body))

    # A repository nothing selects still has a BUILD file, and no target.
    body = nif_precompiled_build("jason", "linux_amd64", {})
    asserts.false(env, "nif_precompiled(" in body, body)
    return unittest.end(env)

nif_repo_test = unittest.make(_nif_repo_test)

def _nif_version_test(ctx):
    env = unittest.begin(ctx)

    # exqlite 0.44.0's checksum.exs, and a plain name.
    asserts.equals(env, (2, 17), nif_version("exqlite-nif-2.17-x86_64-linux-gnu-0.44.0.tar.gz"))
    asserts.equals(env, (2, 16), nif_version("lazy_html-nif-2.16-aarch64-linux-gnu-0.1.17.tar.gz"))
    asserts.equals(env, (2, 9), nif_version("lazy_html-nif-2.9-x86_64-linux-gnu-0.1.17.tar.gz"))

    # The toolchain's own, as the package repository passes it (OTP 29).
    asserts.equals(env, (2, 18), nif_version("nif-2.18"))

    # A make_precompiler_filename holding "nif": the version is the segment
    # after the whole "-nif-", not after the first "nif-".
    asserts.equals(env, (2, 17), nif_version("foo_nif-nif-2.17-x86_64-linux-gnu-1.0.0.tar.gz"))

    # No version at all.
    asserts.equals(env, (0, 0), nif_version("libfoo.so.tar.gz"))
    asserts.equals(env, (0, 0), nif_version("foo-nif-x86_64-linux-gnu-1.0.0.tar.gz"))
    return unittest.end(env)

nif_version_test = unittest.make(_nif_version_test)

def _nif_version_cap_test(ctx):
    env = unittest.begin(ctx)

    # Under OTP 29 (NIF 2.18), a 2.19 build is too new to load: the 2.17 one
    # is fetched, and a platform with only a 2.19 build has none.
    for prefix in ["exqlite", "foo_nif"]:
        sums = """\
%{{
  "{p}-nif-2.17-x86_64-linux-gnu-1.0.0.tar.gz" => "sha256:x17",
  "{p}-nif-2.19-x86_64-linux-gnu-1.0.0.tar.gz" => "sha256:x19",
  "{p}-nif-2.19-aarch64-linux-gnu-1.0.0.tar.gz" => "sha256:a19",
}}
""".format(p = prefix)
        plans, missing = precompiled_plans([_PRECOMPILED], {"checksum.exs": sums}, "1.0.0", (2, 18), ["linux_amd64", "linux_arm64"])
        asserts.equals(env, "x17", plans["linux_amd64"]["make"]["sha256"], prefix)
        asserts.equals(env, {"linux_arm64": "aarch64-linux-gnu, NIF 2.18 or older"}, missing, prefix)
    return unittest.end(env)

nif_version_cap_test = unittest.make(_nif_version_cap_test)

def native_test_suite(name):
    unittest.suite(
        name,
        defaults_test,
        overrides_test,
        unsupported_test,
        nif_make_build_test,
        missing_nif_build_test,
        precompiled_make_test,
        precompiled_rustler_test,
        nif_repo_test,
        nif_version_test,
        nif_version_cap_test,
    )
