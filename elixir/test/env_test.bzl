"""Unit tests for a test's `env` as the launcher exports it (//elixir/private:env.bzl).

A location function names a file by label, as in a native test's env. The
driver changes into the project directory before the suite runs, so each must
expand to an absolute path: the launcher's runfiles directories, then the path.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private:env.bzl", "env_value")

# What ctx.expand_location gives, per template. Anything else is a template
# env_value shouldn't have asked for.
_EXPANSIONS = {
    "$(rlocationpath //pkg:file)": "_main/pkg/file",
    "$(rlocationpath @tools//:bin)": "tools+/bin",
    "$(rlocationpaths //pkg:files)": "_main/pkg/a tools+/b",
    # Bazel single-quotes a path the shell would split or expand.
    "$(rootpath //pkg:odd)": "'pkg/a $b\"c'",
    "$(rootpath //pkg:file)": "pkg/file",
    "$(rootpath @tools//:bin)": "../tools+/bin",
    "$(rootpaths //pkg:files)": "pkg/a ../tools+/b 'pkg/it'\\''s'",
}

def _expand(template):
    if template not in _EXPANSIONS:
        fail("unexpected expansion of " + template)
    return _EXPANSIONS[template]

def _shell_expanded_test(ctx):
    env = unittest.begin(ctx)

    # Without location functions a value is the shell's, as it always was.
    asserts.equals(env, "eu-west", env_value("eu-west", _expand))
    asserts.equals(env, "${TEST_TMPDIR}/scratch", env_value("${TEST_TMPDIR}/scratch", _expand))
    asserts.equals(env, "say \\\"hi\\\"", env_value("say \"hi\"", _expand))
    asserts.equals(env, "$(date +%s)", env_value("$(date +%s)", _expand))
    asserts.equals(env, "$(rootpath)", env_value("$(rootpath)", _expand))
    return unittest.end(env)

shell_expanded_test = unittest.make(_shell_expanded_test)

def _main_repository_test(ctx):
    env = unittest.begin(ctx)

    # The launcher starts in _runfiles_main, the main repository's runfiles
    # directory, which is _runfiles_root/_main.
    asserts.equals(env, "${_runfiles_main}/pkg/file", env_value("$(rootpath //pkg:file)", _expand))
    asserts.equals(env, "${_runfiles_root}/_main/pkg/file", env_value("$(rlocationpath //pkg:file)", _expand))
    return unittest.end(env)

main_repository_test = unittest.make(_main_repository_test)

def _other_repository_test(ctx):
    env = unittest.begin(ctx)

    # A multitool binary, a Hex package's file: ../<repo>/... as a rootpath.
    # Both forms come out the same, with no ../ in it.
    asserts.equals(env, "${_runfiles_root}/tools+/bin", env_value("$(rootpath @tools//:bin)", _expand))
    asserts.equals(env, "${_runfiles_root}/tools+/bin", env_value("$(rlocationpath @tools//:bin)", _expand))
    return unittest.end(env)

other_repository_test = unittest.make(_other_repository_test)

def _location_and_execpath_test(ctx):
    env = unittest.begin(ctx)

    # No exec root when a test runs: both mean the rootpath.
    asserts.equals(env, "${_runfiles_main}/pkg/file", env_value("$(location //pkg:file)", _expand))
    asserts.equals(env, "${_runfiles_root}/tools+/bin", env_value("$(execpath @tools//:bin)", _expand))
    asserts.equals(
        env,
        "${_runfiles_main}/pkg/a ${_runfiles_root}/tools+/b ${_runfiles_main}/pkg/it's",
        env_value("$(execpaths //pkg:files)", _expand),
    )
    return unittest.end(env)

location_and_execpath_test = unittest.make(_location_and_execpath_test)

def _plural_test(ctx):
    env = unittest.begin(ctx)

    # Space-separated, each absolute; a path Bazel quoted is unquoted first.
    asserts.equals(
        env,
        "${_runfiles_main}/pkg/a ${_runfiles_root}/tools+/b ${_runfiles_main}/pkg/it's",
        env_value("$(rootpaths //pkg:files)", _expand),
    )
    asserts.equals(
        env,
        "${_runfiles_root}/_main/pkg/a ${_runfiles_root}/tools+/b",
        env_value("$(rlocationpaths //pkg:files)", _expand),
    )
    return unittest.end(env)

plural_test = unittest.make(_plural_test)

def _within_a_value_test(ctx):
    env = unittest.begin(ctx)

    # Around and between location functions, text stays the shell's.
    asserts.equals(
        env,
        "--tool=${_runfiles_root}/tools+/bin --in=${_runfiles_main}/pkg/file --out=${TEST_TMPDIR}/out",
        env_value("--tool=$(rootpath @tools//:bin) --in=$(location //pkg:file) --out=${TEST_TMPDIR}/out", _expand),
    )

    # A path's own characters are literal: the shell expands none of them.
    asserts.equals(env, "${_runfiles_main}/pkg/a \\$b\\\"c", env_value("$(rootpath //pkg:odd)", _expand))
    return unittest.end(env)

within_a_value_test = unittest.make(_within_a_value_test)

def env_test_suite(name):
    unittest.suite(
        name,
        shell_expanded_test,
        main_repository_test,
        other_repository_test,
        location_and_execpath_test,
        plural_test,
        within_a_value_test,
    )
