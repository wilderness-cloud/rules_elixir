"""Unit tests for mix.exs → mix.bzl, and for mix_project()'s attributes.

//elixir/private:mix_project.bzl renders mix.bzl; //elixir/private:project.bzl
merges each target's dict with the attributes mix_project() defaults to.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private:mix_project.bzl", "path_dep_package", "render_deps_hub", "render_mix_bzl")
load("//elixir/private:project.bzl", "merge_attrs")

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
        "shop_deps",
    )

    # Hex deps follow the root's hub, this one's while none is set, as Mix
    # resolves a path dep's deps against the root project's lock. Path deps
    # point back into the repository mix.exs is in, by canonical name.
    asserts.true(env, 'Label("@elixir_deps//shop_deps:jason")' in out, out)
    asserts.true(env, 'Label("@elixir_deps//shop_deps:esbuild")' in out, out)
    asserts.false(env, 'Label("//:jason")' in out, out)
    asserts.true(env, 'Label("@@{}//apps/core:core")'.format(mix_exs.repo_name) in out, out)
    asserts.true(env, "def mix_deps():" in out, out)
    asserts.true(env, "def mix_build_deps():" in out, out)

    # Per env: core only in test.
    test_block = out[out.index('"test": ['):out.index('"prod": [')]
    asserts.true(env, "apps/core:core" in test_block, test_block)
    asserts.equals(env, 1, out.count("apps/core:core"))

    # mix_project: the facts per env, the path dependency's mix.exs for the
    # lock test, no format test without a .formatter.exs, and the hub its
    # root targets default to.
    asserts.true(env, "def mix_project(**kwargs):" in out, out)
    asserts.true(env, '"test/support"' in out[out.index("_PROJECT = {"):], out)
    asserts.true(env, 'Label("@@{}//apps/core:mix.exs")'.format(mix_exs.repo_name) in out, out)
    asserts.true(env, "_FORMATTER = None" in out, out)
    asserts.true(env, '_hub = "shop_deps",' in out, out)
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
        "deps",
    )

    # import_deps as the packages' files; one the lock lacks (which `mix
    # format` would reject too) is left to the format test to report.
    asserts.true(env, 'Label("//:ecto.files")' in out, out)
    asserts.false(env, "unlocked" in out, out)
    asserts.true(env, "plugins = True," in out, out)
    asserts.true(env, 'srcs = [".formatter.exs", "lib/**/*.ex"],' in out, out)
    return unittest.end(env)

render_formatter_test = unittest.make(_render_formatter_test)

def _alias(build, name):
    """The `alias(name = <name>, ...)` line of a generated BUILD file."""
    prefix = "alias(name = {},".format(repr(name))
    found = [line for line in build.split("\n") if line.startswith(prefix)]
    return found[0] if found else None

def _render_deps_hub_test(ctx):
    env = unittest.begin(ctx)

    # A library with a lock of its own (bus_deps), used by two apps.
    files = render_deps_hub({
        "shop_deps": ["jason", "phoenix_pubsub", "plug"],
        "bus_deps": ["phoenix_pubsub", "stream_data"],
        "chat_deps": ["jason", "phoenix_pubsub"],
    })
    asserts.equals(env, ["BUILD.bazel", "bus_deps/BUILD.bazel", "chat_deps/BUILD.bazel", "shop_deps/BUILD.bazel"], sorted(files))

    # //:<pkg>: the root's hub's package, else the first hub that has it.
    root = files["BUILD.bazel"]
    asserts.true(env, '"{}": "shop_deps"'.format(Label("//elixir/settings:hub")) in root, root)
    pubsub = _alias(root, "phoenix_pubsub")
    asserts.true(env, '":hub_chat_deps": "@chat_deps//:phoenix_pubsub"' in pubsub, pubsub)
    asserts.true(env, '"//conditions:default": "@bus_deps//:phoenix_pubsub"' in pubsub, pubsub)

    # //<hub>:<pkg>, what bus's mix.bzl gives its app: inside shop or chat,
    # their phoenix_pubsub; built or tested on its own, its lock's.
    bus = files["bus_deps/BUILD.bazel"]
    pubsub = _alias(bus, "phoenix_pubsub")
    asserts.true(env, '"//:hub_shop_deps": "@shop_deps//:phoenix_pubsub"' in pubsub, pubsub)
    asserts.true(env, '"//:hub_chat_deps": "@chat_deps//:phoenix_pubsub"' in pubsub, pubsub)
    asserts.true(env, '"//conditions:default": "@bus_deps//:phoenix_pubsub"' in pubsub, pubsub)
    asserts.false(env, "hub_bus_deps" in pubsub, pubsub)

    # A package only its own lock has needs no select.
    asserts.equals(env, 'alias(name = "stream_data", actual = "@bus_deps//:stream_data")', _alias(bus, "stream_data"))

    # The hub's own packages only.
    asserts.equals(env, None, _alias(bus, "jason"))
    jason = _alias(files["shop_deps/BUILD.bazel"], "jason")
    asserts.true(env, '"//:hub_chat_deps": "@chat_deps//:jason"' in jason, jason)
    asserts.true(env, '"//conditions:default": "@shop_deps//:jason"' in jason, jason)
    return unittest.end(env)

render_deps_hub_test = unittest.make(_render_deps_hub_test)

# What mix_project() gives a test: test/ without its tests and helper as data.
_TEST_DEFAULTS = {
    "name": "test",
    "srcs": ["test/shop_test.exs"],
    "data": ["test/fixtures/order.json", "test/support/factory.exs"],
    "app": ":shop",
}

def _merge_attrs_test(ctx):
    env = unittest.begin(ctx)

    # A key replaces the default's value; the rest stay.
    merged = merge_attrs(_TEST_DEFAULTS, {"data": ["Dockerfile"], "size": "medium"}, "test")
    asserts.equals(env, ["Dockerfile"], merged["data"])
    asserts.equals(env, "medium", merged["size"])
    asserts.equals(env, ["test/shop_test.exs"], merged["srcs"])
    asserts.equals(env, ":shop", merged["app"])

    # extra_data adds to the default, in order. An entry the default already
    # has isn't listed twice, which Bazel would reject.
    merged = merge_attrs(_TEST_DEFAULTS, {"extra_data": ["Dockerfile", "test/fixtures/order.json", "//k8s:manifests"]}, "test")
    asserts.equals(env, ["test/fixtures/order.json", "test/support/factory.exs", "Dockerfile", "//k8s:manifests"], merged["data"])
    asserts.false(env, "extra_data" in merged, str(merged))

    # extra_srcs likewise; extra_deps, with no default, is the list itself.
    merged = merge_attrs(_TEST_DEFAULTS, {"extra_srcs": ["features/steps_test.exs"], "extra_deps": [":fakes"]}, "test")
    asserts.equals(env, ["test/shop_test.exs", "features/steps_test.exs"], merged["srcs"])
    asserts.equals(env, [":fakes"], merged["deps"])
    asserts.false(env, "extra_srcs" in merged or "extra_deps" in merged, str(merged))

    # Both: extra_data adds to the caller's data, not the default's.
    merged = merge_attrs(_TEST_DEFAULTS, {"data": ["a.json"], "extra_data": ["b.json"]}, "test")
    asserts.equals(env, ["a.json", "b.json"], merged["data"])

    # Other extra_ names are attributes of their own (elixir_app's
    # extra_applications and extra_priv) and pass through as they are.
    merged = merge_attrs(
        {"name": "shop", "priv": ["priv/repo/seeds.exs"]},
        {"extra_applications": ["crypto"], "extra_priv": {":static": "static"}},
        "the app",
    )
    asserts.equals(env, ["crypto"], merged["extra_applications"])
    asserts.equals(env, {":static": "static"}, merged["extra_priv"])
    asserts.equals(env, ["priv/repo/seeds.exs"], merged["priv"])
    return unittest.end(env)

merge_attrs_test = unittest.make(_merge_attrs_test)

def mix_project_test_suite(name):
    unittest.suite(
        name,
        path_dep_package_test,
        render_mix_bzl_test,
        render_formatter_test,
        render_deps_hub_test,
        merge_attrs_test,
    )
