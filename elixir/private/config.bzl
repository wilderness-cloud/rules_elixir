"""elixir_config: an application's config/ directory as a Bazel target."""

load(":providers.bzl", "ElixirConfigInfo")

def _elixir_config_impl(ctx):
    files = ctx.files.srcs
    if ctx.file.entry:
        files = files + [ctx.file.entry]
    runtime = ctx.file.runtime
    return [
        ElixirConfigInfo(
            entry = ctx.file.entry,
            files = depset(files),
            runtime = runtime,
        ),
        DefaultInfo(files = depset(files + ([runtime] if runtime else []))),
    ]

elixir_config = rule(
    implementation = _elixir_config_impl,
    doc = """Compile-time config for an Elixir application.

    elixir_config(
        name = "config",
        entry = "config/config.exs",
        srcs = glob(["config/*.exs"], exclude = ["config/runtime.exs"]),
        runtime = "config/runtime.exs",
    )
""",
    attrs = {
        "entry": attr.label(allow_single_file = [".exs"], doc = "config/config.exs"),
        "srcs": attr.label_list(allow_files = [".exs"], doc = "Every script entry may import_config."),
        "runtime": attr.label(allow_single_file = [".exs"], doc = "config/runtime.exs (release boot only)."),
    },
    provides = [ElixirConfigInfo],
)
