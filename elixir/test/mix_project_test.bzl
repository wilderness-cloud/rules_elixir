"""Unit tests for mix.exs → mix.bzl (//elixir/private:mix_project.bzl)."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private:mix_project.bzl", "path_dep_package", "render_mix_bzl")

def _path_dep_package_test(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "packages/bus", path_dep_package("apps/shop", "../../packages/bus"))
    asserts.equals(env, "apps/shop/core", path_dep_package("apps/shop", "core"))
    asserts.equals(env, "apps/shop/y", path_dep_package("apps/shop", "./x/../y"))
    asserts.equals(env, "libs/core", path_dep_package("", "libs/core"))
    asserts.equals(env, "core", path_dep_package("apps", "../core/"))
    return unittest.end(env)

path_dep_package_test = unittest.make(_path_dep_package_test)

def _render_mix_bzl_test(ctx):
    env = unittest.begin(ctx)
    mix_exs = Label("//apps/shop:mix.exs")
    jason = {"name": "jason", "path": None}
    core = {"name": "core", "path": "../core"}
    esbuild = {"name": "esbuild", "path": None}
    out = render_mix_bzl(
        mix_exs,
        {
            "dev": {"deps": [jason], "build_deps": [esbuild]},
            "test": {"deps": [jason, core], "build_deps": []},
            "prod": {"deps": [jason], "build_deps": []},
        },
        {"esbuild": "0.10.0", "jason": "1.4.5"},
    )

    # Hex deps are the hub's own targets; path deps point back into the
    # repository mix.exs is in, by canonical name.
    asserts.true(env, 'Label("//:jason")' in out, out)
    asserts.true(env, 'Label("//:esbuild")' in out, out)
    asserts.true(env, 'Label("@@{}//apps/core:core")'.format(mix_exs.repo_name) in out, out)
    asserts.true(env, "def mix_deps():" in out, out)
    asserts.true(env, "def mix_build_deps():" in out, out)

    # Per env: core only in test.
    test_block = out[out.index('"test": ['):out.index('"prod": [')]
    asserts.true(env, "apps/core:core" in test_block, test_block)
    asserts.equals(env, 1, out.count("apps/core:core"))
    return unittest.end(env)

render_mix_bzl_test = unittest.make(_render_mix_bzl_test)

def mix_project_test_suite(name):
    unittest.suite(
        name,
        path_dep_package_test,
        render_mix_bzl_test,
    )
