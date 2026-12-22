"""Unit tests for native.bzl: which shape provides a package's NIF."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private/hex:native.bzl", "native_plan", "nif_make_build")

# What inspect.exs reports, as in examples/nifs.
_PRECOMPILED = {"kind": "make", "url": "https://example.com/v1/@{artefact_filename}", "checksum_file": "checksum.exs"}
_MAKE = {"kind": "make", "makefile": "Makefile", "targets": ["all"], "cwd": ".", "env": {}, "env_resolved": True}
_EXQLITE = {"precompiled": [_PRECOMPILED], "source": _MAKE}
_ARGON2 = {"precompiled": [], "source": _MAKE}

def _defaults_test(ctx):
    env = unittest.begin(ctx)

    # Published artifacts win, as Mix fetches them by default...
    plan = native_plan("exqlite", _EXQLITE, "")
    asserts.equals(env, [_PRECOMPILED], plan.precompiled)
    asserts.equals(env, None, plan.make)
    asserts.equals(env, None, plan.error)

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
    asserts.equals(env, 'load("@rules_elixir//elixir/private:nif.bzl", "nif_make")', load_stmt)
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

def native_test_suite(name):
    unittest.suite(
        name,
        defaults_test,
        overrides_test,
        unsupported_test,
        nif_make_build_test,
    )
