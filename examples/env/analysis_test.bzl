"""A label in `env` that the test doesn't depend on fails at analysis, as a native test's does."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

def _undeclared_label_test(ctx):
    env = analysistest.begin(ctx)

    # Bazel's message names the label, and calls each location function
    # $(location): "label '//env:motd.txt' in $(location) expression is not
    # a declared prerequisite of this rule".
    asserts.expect_failure(env, "label '//env:motd.txt'")
    asserts.expect_failure(env, "is not a declared prerequisite of this rule")
    return analysistest.end(env)

undeclared_label_test = analysistest.make(_undeclared_label_test, expect_failure = True)
