"""Unit tests for the root transitions (//elixir/private:beam_app.bzl).

Mix applies the root project's config and lock alone: a path dependency's
config/ is never loaded, and its deps resolve against the root's mix.lock.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private:beam_app.bzl", "CONFIG_FLAG", "ENV_FLAG", "HUB_FLAG", "ROOTED_FLAG", "app_settings", "root_settings")

_NO_CONFIG = Label("//elixir/settings:no_config")

# Nothing has set anything: a target built on its own (bazel build //lib).
_TOP = {CONFIG_FLAG: _NO_CONFIG, ENV_FLAG: "prod", HUB_FLAG: "", ROOTED_FLAG: False}

# A library that is a path dep and is tested on its own: mix_project gives it
# its own config and hub.
_BUS = struct(config = Label("//packages/bus:config"), hub = "bus_deps")
_SHOP = struct(config = Label("//apps/shop:config"), hub = "shop_deps")

def _alone_test(ctx):
    env = unittest.begin(ctx)

    # Built on its own, the library is the root: its config and its lock.
    bus = app_settings(_TOP, _BUS)
    asserts.equals(env, _BUS.config, bus[CONFIG_FLAG])
    asserts.equals(env, "bus_deps", bus[HUB_FLAG])
    asserts.equals(env, "prod", bus[ENV_FLAG])
    asserts.true(env, bus[ROOTED_FLAG])
    return unittest.end(env)

alone_test = unittest.make(_alone_test)

def _consumer_wins_test(ctx):
    env = unittest.begin(ctx)

    # The shop app is the root; the library under it keeps the shop's config
    # and hub, its own notwithstanding.
    shop = app_settings(_TOP, _SHOP)
    bus = app_settings(shop, _BUS)
    asserts.equals(env, _SHOP.config, bus[CONFIG_FLAG])
    asserts.equals(env, "shop_deps", bus[HUB_FLAG])
    asserts.equals(env, shop, bus)

    # Under the shop's test (MIX_ENV=test) too, and the shop app with it.
    test = root_settings(_TOP, _SHOP, env = "test")
    asserts.equals(env, test, app_settings(test, _SHOP))
    asserts.equals(env, test, app_settings(app_settings(test, _SHOP), _BUS))
    asserts.equals(env, "test", app_settings(test, _BUS)[ENV_FLAG])
    return unittest.end(env)

consumer_wins_test = unittest.make(_consumer_wins_test)

def _root_without_config_test(ctx):
    env = unittest.begin(ctx)

    # A root with no config compiles everything against none, as Mix in a
    # project without config/ does: the library's own config isn't loaded.
    plain = app_settings(_TOP, struct(config = None, hub = "app_deps"))
    bus = app_settings(plain, _BUS)
    asserts.equals(env, _NO_CONFIG, bus[CONFIG_FLAG])
    asserts.equals(env, "app_deps", bus[HUB_FLAG])
    return unittest.end(env)

root_without_config_test = unittest.make(_root_without_config_test)

def _tests_and_releases_are_roots_test(ctx):
    env = unittest.begin(ctx)

    # A test or release always sets its own: one in another root's data (a
    # release a test boots, say) still builds as `mix release` would.
    shop_test = root_settings(_TOP, _SHOP, env = "test")
    release = root_settings(shop_test, _BUS, env = "prod")
    asserts.equals(env, _BUS.config, release[CONFIG_FLAG])
    asserts.equals(env, "bus_deps", release[HUB_FLAG])
    asserts.equals(env, "prod", release[ENV_FLAG])
    asserts.true(env, release[ROOTED_FLAG])

    # Without config or hub of its own, it keeps what it was given.
    bare = root_settings(_TOP, struct(), env = "test")
    asserts.equals(env, _NO_CONFIG, bare[CONFIG_FLAG])
    asserts.equals(env, "", bare[HUB_FLAG])
    return unittest.end(env)

tests_and_releases_are_roots_test = unittest.make(_tests_and_releases_are_roots_test)

def root_test_suite(name):
    unittest.suite(
        name,
        alone_test,
        consumer_wins_test,
        root_without_config_test,
        tests_and_releases_are_roots_test,
    )
