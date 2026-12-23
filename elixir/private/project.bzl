"""mix_project: a Mix project's targets, from what its mix.exs declares.

Loaded from the hub of the project's lock, which evaluated mix.exs (per Mix
env) and .formatter.exs when it was fetched:

    load("@deps//:mix.bzl", "mix_project")

    mix_project()

in the BUILD file beside mix.exs declares what `mix` gives the project:

| Target       | As                                         | When                               |
|--------------|--------------------------------------------|------------------------------------|
| `config`     | config/*.exs                               | config/config.exs exists           |
| `<app>`      | `mix compile`                              | always                             |
| `test`       | `mix test`                                 | <test_path>/test_helper.exs exists |
| `format`     | `mix format --check-formatted`             | .formatter.exs exists              |
| `format_fix` | `mix format` (`bazel run //:format_fix`)   | with `format`; tagged manual       |
| `lock`       | `mix deps.unlock --check-unused`           | mix.lock exists                    |
| `iex`        | `iex -S mix` (`bazel run //:iex`)          | always; tagged manual              |
| `release`    | `MIX_ENV=prod mix release`                 | `release = True`                   |

The app gets its name, version, application/0, elixirc_paths (per env, so
test/support compiles under test), elixirc/erlc options and custom Mix
compilers from mix.exs. The format test gets .formatter.exs's inputs and
import_deps, and loads every dependency when it has plugins, as `mix format`
does. `format_fix` is the same formatter over the same files, writing them
back into the workspace; `format = False` or a dict sets both.

Every target here that can be a root (the app, test, format, format_fix, iex
and release) gets `config` (when there is one) and `hub = <this lock's hub>`,
so each compiles its graph as Mix in this directory would: path deps' Hex
deps from this mix.lock, and this project's config. When the app is another
project's path dependency, the other project's root sets both instead, and
this project's config/ and mix.lock play no part, as under Mix.

A target's dict (for the app, the macro's other arguments) sets its
attributes over the defaults, each key replacing the default's value.
`extra_srcs`, `extra_data` and `extra_deps` add to the default list instead, so

    mix_project(test = {"extra_data": ["Dockerfile"]})

keeps the fixtures under test/ and adds the Dockerfile. The format and lock
tests are `size = "small"` (they take a second or two); the test keeps
Bazel's default, as suites vary too much to guess.

It is a macro (not a symbolic one): it globs the project's directories by
Mix's conventions, and Bazel allows glob() only in a BUILD file or a legacy
macro.
"""

load(":beam_app.bzl", "elixir_app")
load(":config.bzl", "elixir_config")
load(":mix_project.bzl", "per_env")
load(":release.bzl", "elixir_release")
load(":test.bzl", "elixir_format_fix", "elixir_format_test", "elixir_iex", "elixir_test", "mix_lock_test")

_ENVS = ["dev", "test", "prod"]

# What `format` may set that `format_fix`, run by `bazel run`, doesn't take:
# the attributes only a test has, and the fix target the test names.
_TEST_ONLY_ATTRS = ["env_inherit", "fix_target", "flaky", "local", "shard_count", "size", "timeout"]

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

# The list attributes a caller can add to with extra_<attr>, as well as
# replace with <attr>.
_EXTENDABLE = ["srcs", "data", "deps"]

def merge_attrs(defaults, attrs, what):
    """A target's attributes: the macro's defaults, with the caller's over them.

    `<attr>` replaces the default. `extra_srcs`, `extra_data` and `extra_deps`
    add to it instead (to the caller's `<attr>`, when both are given). An
    entry the list already has is left out, as Bazel rejects a label listed
    twice; when either side is a select(), the two are concatenated as they
    are.

    Args:
        defaults: the attributes the macro declares the target with.
        attrs: the caller's: the target's dict, or the app's arguments.
        what: the target, for errors.

    Returns:
        The attributes to declare the target with.
    """
    merged = dict(defaults)
    extras = {}
    for key, value in attrs.items():
        attr = key.removeprefix("extra_")
        if attr != key and attr in _EXTENDABLE:
            extras[attr] = value
        else:
            merged[key] = value
    for attr, extra in extras.items():
        if type(extra) not in ["list", "select"]:
            fail("mix_project: {}'s extra_{} takes a list or a select(), not {}".format(what, attr, repr(extra)), stack_trace = False)
        base = merged.get(attr)
        if base == None:
            merged[attr] = extra
        elif type(base) == "list" and type(extra) == "list":
            listed = {x: True for x in base}
            merged[attr] = base + [x for x in extra if x not in listed]
        else:
            merged[attr] = base + extra
    return merged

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
            services, size, ...) over the defaults. In every dict,
            extra_srcs, extra_data and extra_deps add to the default list
            where srcs, data and deps replace it.
        format: True, False, or a dict of elixir_format_test attributes.
            Small by default. It switches format_fix too, which takes the
            same attributes but for the test-only ones (size, timeout...).
        lock: True, False, or a dict of mix_lock_test attributes. Small by
            default.
        iex: True, False, or a dict of elixir_iex attributes.
        release: False, True, or a dict of elixir_release attributes (app_priv,
            ...). Off by default: it builds the whole project for prod.
        **kwargs: elixir_app attributes, over (and replacing) the defaults:
            warnings_as_errors, visibility, priv, ... extra_srcs, extra_data
            and extra_deps add to the defaults instead.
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
    elixir_app(**merge_attrs(attrs, kwargs, "the app"))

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
        elixir_test(**merge_attrs(attrs, test_attrs, "test"))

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
            size = "small",
            **root_attrs
        )
        attrs = merge_attrs(attrs, format_attrs, "format")
        fix_name = attrs["name"] + "_fix"
        attrs.setdefault("fix_target", "//{}:{}".format(native.package_name(), fix_name))
        elixir_format_test(**attrs)

        # `bazel run //:format_fix`: the same formatter over the same files
        # (extra_srcs included), writing them back. Manual, as nothing builds
        # it but that.
        fix_attrs = {k: v for k, v in attrs.items() if k not in _TEST_ONLY_ATTRS}
        fix_attrs.update(name = fix_name, tags = attrs.get("tags", []) + ["manual"])
        elixir_format_fix(**fix_attrs)

    lock_attrs = _options(lock, "lock")
    if lock_attrs != None and _glob(["mix.lock"], []):
        attrs = dict(
            name = "lock",
            lock = "mix.lock",
            mix_exs = "mix.exs",
            graph = _graph,
            path_deps = _path_deps,
            size = "small",
        )
        mix_lock_test(**merge_attrs(attrs, lock_attrs, "lock"))

    iex_attrs = _options(iex, "iex")
    if iex_attrs != None:
        # Manual: `bazel build //...` would otherwise build the whole project
        # for dev too. `bazel run //:iex` builds it when asked.
        attrs = dict(name = "iex", app = ":" + app, mix_exs = "mix.exs", tags = ["manual"], **root_attrs)
        elixir_iex(**merge_attrs(attrs, iex_attrs, "iex"))

    release_attrs = _options(release, "release")
    if release_attrs != None:
        attrs = dict(name = "release", app = ":" + app, mix_exs = "mix.exs", **root_attrs)
        elixir_release(**merge_attrs(attrs, release_attrs, "release"))
