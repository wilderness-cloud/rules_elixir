"""mix_project: a Mix project's targets, from what its mix.exs declares.

Loaded from the hub of the project's lock, which evaluated mix.exs (per Mix
env) and .formatter.exs when it was fetched:

    load("@deps//:mix.bzl", "mix_project")

    mix_project()

in the BUILD file beside mix.exs declares what `mix` gives the project:

| Target    | As                                  | When                              |
|-----------|-------------------------------------|-----------------------------------|
| `config`  | config/*.exs                        | config/config.exs exists          |
| `<app>`   | `mix compile`                       | always                            |
| `test`    | `mix test`                          | <test_path>/test_helper.exs exists|
| `format`  | `mix format --check-formatted`      | .formatter.exs exists             |
| `lock`    | `mix deps.unlock --check-unused`    | mix.lock exists                   |
| `iex`     | `iex -S mix` (`bazel run //:iex`)   | always; tagged manual             |
| `release` | `MIX_ENV=prod mix release`          | `release = True`                  |

The app gets its name, version, application/0, elixirc_paths (per env, so
test/support compiles under test), elixirc/erlc options and custom Mix
compilers from mix.exs. The format test gets .formatter.exs's inputs and
import_deps, and loads every dependency when it has plugins, as `mix format`
does.

Every target here that can be a root (the app, test, format, iex and release)
gets `config` (when there is one) and `hub = <this lock's hub>`, so each
compiles its graph as Mix in this directory would: path deps' Hex deps from
this mix.lock, and this project's config. When the app is another project's
path dependency, the other project's root sets both instead, and this
project's config/ and mix.lock play no part, as under Mix.

It is a macro (not a symbolic one): it globs the project's directories by
Mix's conventions, and Bazel allows glob() only in a BUILD file or a legacy
macro.
"""

load(":beam_app.bzl", "elixir_app")
load(":config.bzl", "elixir_config")
load(":mix_project.bzl", "per_env")
load(":release.bzl", "elixir_release")
load(":test.bzl", "elixir_format_test", "elixir_iex", "elixir_test", "mix_lock_test")

_ENVS = ["dev", "test", "prod"]

def _under(path, pattern):
    path = path.rstrip("/")
    return pattern if path in ["", "."] else path + "/" + pattern

def _glob(patterns, exclude):
    return native.glob(patterns, exclude = exclude, allow_empty = True) if patterns else []

def _each_env(values):
    """A plain value when every env agrees, else a select() over the env."""
    if values["dev"] == values["test"] and values["test"] == values["prod"]:
        return values["dev"]
    return per_env(values)

def _files(project, key, patterns, exclude):
    """Per env: the files `patterns` match under each of the env's `key` paths."""
    return _each_env({
        env: _glob([_under(p, pat) for p in project[env][key] for pat in patterns], exclude)
        for env in _ENVS
    })

def _options(value, what):
    if value == True:
        return {}
    if value == False or value == None:
        return None
    if type(value) == "dict":
        return value
    fail("mix_project: {} takes True, False or a dict of the target's attributes, not {}".format(what, repr(value)), stack_trace = False)

def mix_project(
        _project,
        _formatter,
        _deps,
        _build_deps,
        _graph,
        _path_deps,
        _mix_exs,
        _hub,
        name = None,
        exclude = [],
        test = True,
        format = True,
        lock = True,
        iex = True,
        release = False,
        **kwargs):
    """A Mix project's targets. Called through `@<hub>//:mix.bzl`, which fills in the `_` arguments.

    Args:
        _project: per env, what mix.exs declares (hex/project.exs).
        _formatter: what .formatter.exs declares, or None.
        _deps: per env, the runtime dependencies' labels.
        _build_deps: per env, the `runtime: false` dependencies' labels.
        _graph: the hub's lock graph, for the lock test.
        _path_deps: mix.exs of every path dependency, for the lock test.
        _mix_exs: the hub's mix.exs; the macro must be called in its package.
        _hub: the hub's name, every root target's default `hub`.
        name: the app target's name. Defaults to the app's name in mix.exs.
        exclude: glob patterns no target may pick up: what Mix tasks write into
            the source tree, such as priv/static/assets/** from `mix assets.deploy`.
        test: True, False, or a dict of elixir_test attributes (ecto_repos,
            services, size, ...) on top of the defaults.
        format: True, False, or a dict of elixir_format_test attributes.
        lock: True, False, or a dict of mix_lock_test attributes.
        iex: True, False, or a dict of elixir_iex attributes.
        release: False, True, or a dict of elixir_release attributes (app_priv,
            ...). Off by default: it builds the whole project for prod.
        **kwargs: elixir_app attributes, on top of (and replacing) the defaults:
            warnings_as_errors, visibility, priv, ...
    """
    if native.package_name() != _mix_exs.package:
        fail("mix_project: call it in the BUILD file beside {}, not in //{}".format(_mix_exs, native.package_name()), stack_trace = False)
    app_name = _project["dev"]["app"]
    if not app_name:
        fail("mix_project: {} has no :app (an umbrella's root has none: call mix_project in each app instead)".format(_mix_exs), stack_trace = False)
    app = name or app_name

    config = None
    if _glob(["config/config.exs"], exclude):
        runtime = _glob(["config/runtime.exs"], exclude)
        elixir_config(
            name = "config",
            srcs = _glob(["config/**/*.exs"], exclude + ["config/runtime.exs"]),
            entry = "config/config.exs",
            runtime = runtime[0] if runtime else None,
        )
        config = ":config"

    # What each root target compiles its graph against (see the docstring).
    root_attrs = {"config": config, "hub": _hub} if config else {"hub": _hub}

    compilers = {env: _project[env]["compilers"] for env in _ENVS}
    attrs = dict(
        name = app,
        app_name = app_name,
        srcs = _files(_project, "elixirc_paths", ["**/*.ex"], exclude),
        erlang_srcs = _files(_project, "erlc_paths", ["**/*.erl"], exclude),
        leex_srcs = _files(_project, "erlc_paths", ["**/*.xrl"], exclude),
        yecc_srcs = _files(_project, "erlc_paths", ["**/*.yrl"], exclude),
        hdrs = _glob(["include/**/*.hrl"] + [_under(p, "**/*.hrl") for env in _ENVS for p in _project[env]["erlc_paths"]], exclude),
        # Read at compile time: embed_templates, @external_resource, ...
        data = _glob(
            [_under(p, "**") for env in _ENVS for p in _project[env]["elixirc_paths"]],
            exclude + ["**/*.ex"],
        ),
        priv = _glob(["priv/**"], exclude),
        mix_exs = "mix.exs",
        version = _each_env({env: _project[env]["version"] for env in _ENVS}),
        app_spec_etf = _each_env({env: _project[env]["app_spec_etf"] for env in _ENVS}),
        elixirc_opts_etf = _each_env({env: _project[env]["elixirc_opts_etf"] for env in _ENVS}),
        erlc_opts_etf = _each_env({env: _project[env]["erlc_opts_etf"] for env in _ENVS}),
        mix_compilers = _each_env(compilers),
        # A custom compiler is what writes into Mix.Project.build_path()
        # (phoenix_live_view's colocated hooks): keep it as an output.
        capture_build_path = any([compilers[env] for env in _ENVS]),
        deps = _each_env(_deps),
        build_deps = _each_env(_build_deps),
        **root_attrs
    )
    attrs.update(kwargs)
    elixir_app(**attrs)

    test_paths = _project["test"]["test_paths"]
    helpers = _glob([_under(p, "test_helper.exs") for p in test_paths], exclude)
    test_attrs = _options(test, "test")
    if test_attrs != None and helpers:
        attrs = dict(
            name = "test",
            srcs = _glob([_under(p, "**/*_test.exs") for p in test_paths], exclude),
            test_helper = helpers[0],
            # Fixtures and support scripts the tests read.
            data = _glob([_under(p, "**") for p in test_paths], exclude + helpers + ["**/*_test.exs"]),
            app = ":" + app,
            mix_exs = "mix.exs",
            **root_attrs
        )
        attrs.update(test_attrs)
        elixir_test(**attrs)

    format_attrs = _options(format, "format")
    if format_attrs != None and _formatter != None:
        attrs = dict(
            name = "format",
            srcs = _glob(_formatter.srcs, exclude),
            import_deps = _formatter.import_deps,
            # `mix format` loads every dependency (of the dev env, the one it
            # runs in) before it runs plugins.
            deps = (_deps["dev"] + _build_deps["dev"]) if _formatter.plugins else [],
            mix_exs = "mix.exs",
            **root_attrs
        )
        attrs.update(format_attrs)
        elixir_format_test(**attrs)

    lock_attrs = _options(lock, "lock")
    if lock_attrs != None and _glob(["mix.lock"], []):
        attrs = dict(
            name = "lock",
            lock = "mix.lock",
            mix_exs = "mix.exs",
            graph = _graph,
            path_deps = _path_deps,
        )
        attrs.update(lock_attrs)
        mix_lock_test(**attrs)

    iex_attrs = _options(iex, "iex")
    if iex_attrs != None:
        # Manual: `bazel build //...` would otherwise build the whole project
        # for dev too. `bazel run //:iex` builds it when asked.
        attrs = dict(name = "iex", app = ":" + app, mix_exs = "mix.exs", tags = ["manual"], **root_attrs)
        attrs.update(iex_attrs)
        elixir_iex(**attrs)

    release_attrs = _options(release, "release")
    if release_attrs != None:
        attrs = dict(name = "release", app = ":" + app, mix_exs = "mix.exs", **root_attrs)
        attrs.update(release_attrs)
        elixir_release(**attrs)
