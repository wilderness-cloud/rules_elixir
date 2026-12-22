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

_PROJECT = {"app": "shop", "version": "0.1.0", "elixirc_paths": ["lib"], "compilers": []}

def _render_mix_bzl_test(ctx):
    env = unittest.begin(ctx)
    mix_exs = Label("//apps/shop:mix.exs")
    jason = {"name": "jason", "path": None}
    core = {"name": "core", "path": "../core"}
    esbuild = {"name": "esbuild", "path": None}
    out = render_mix_bzl(
        mix_exs,
        {
            "dev": {"deps": [jason], "build_deps": [esbuild], "project": _PROJECT},
            "test": {"deps": [jason, core], "build_deps": [], "project": _PROJECT | {"elixirc_paths": ["lib", "test/support"]}},
            "prod": {"deps": [jason], "build_deps": [], "project": _PROJECT},
            "formatter": None,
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

    # mix_project: the facts per env, the path dependency's mix.exs for the
    # lock test, no format test without a .formatter.exs.
    asserts.true(env, "def mix_project(**kwargs):" in out, out)
    asserts.true(env, '"test/support"' in out[out.index("_PROJECT = {"):], out)
    asserts.true(env, 'Label("@@{}//apps/core:mix.exs")'.format(mix_exs.repo_name) in out, out)
    asserts.true(env, "_FORMATTER = None" in out, out)
    return unittest.end(env)

render_mix_bzl_test = unittest.make(_render_mix_bzl_test)

def _render_formatter_test(ctx):
    env = unittest.begin(ctx)
    no_deps = {"deps": [], "build_deps": [], "project": _PROJECT}
    out = render_mix_bzl(
        Label("//:mix.exs"),
        {
            "dev": no_deps,
            "test": no_deps,
            "prod": no_deps,
            "formatter": {"import_deps": ["ecto", "unlocked"], "plugins": True, "srcs": [".formatter.exs", "lib/**/*.ex"]},
        },
        {"ecto": "3.13.0"},
    )

    # import_deps as the packages' files; one the lock lacks (which `mix
    # format` would reject too) is left to the format test to report.
    asserts.true(env, 'Label("//:ecto.files")' in out, out)
    asserts.false(env, "unlocked" in out, out)
    asserts.true(env, "plugins = True," in out, out)
    asserts.true(env, 'srcs = [".formatter.exs", "lib/**/*.ex"],' in out, out)
    return unittest.end(env)

render_formatter_test = unittest.make(_render_formatter_test)

def mix_project_test_suite(name):
    unittest.suite(
        name,
        path_dep_package_test,
        render_mix_bzl_test,
        render_formatter_test,
    )
