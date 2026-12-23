# Examples

One Bazel workspace, a package per feature. Each package is also an ordinary
Mix project, so `mix test` works in it too.

[`MODULE.bazel`](MODULE.bazel) names the module `rules_elixir`
(`repo_name = "rules_elixir"`), so the labels here read `@rules_elixir//…`.
With a plain `bazel_dep(name = "wilderness_rules_elixir", …)`, write
`@wilderness_rules_elixir//…` instead.

```sh
cd examples
bazel test //...
```

| Package | Shows |
|---|---|
| [`simple`](simple/BUILD.bazel) | `elixir_app`, `elixir_test` (with doctests), `elixir_format_test`, `elixir_iex` |
| [`erlang`](erlang/BUILD.bazel) | `erlang_app` for a rebar3 layout: leex, yecc, `include/`, `.app.src` |
| [`hex_deps`](hex_deps/BUILD.bazel) | Hex packages from `mix.lock` via `mix_deps()`, a rebar3 package, an optional dependency, a test-only dependency, `import_deps`, `mix_lock_test` |
| [`config`](config/BUILD.bazel) | `elixir_config`: compile-time config per Mix env, `config/runtime.exs`, `config :logger` applied when the app starts, `elixir_run_test` in `prod` |
| [`env`](env/BUILD.bazel) | A test's `env` naming files by label: `$(rootpath)` and `$(rlocationpath)` of a file here and of a binary in another repository, as absolute paths that hold after the test changes into the project directory; `${TEST_TMPDIR}` still expands |
| [`release`](release/BUILD.bazel) | `elixir_release` with `rel/` templates, booted by a shell test through `bin/clock` |
| [`path_deps`](path_deps/storefront/BUILD.bazel) | a library used as a path dependency and also tested on its own, both through `mix_project()`: inside the app, the app's config and lock apply; on its own, its own |
| [`nifs`](nifs/BUILD.bazel) | NIF packages in each shape: precompiled (cc_precompiler, rustler_precompiled) and built from source with their own Makefile (`elixir.override(native = "source")`), under the zig C toolchain for Linux and Xcode's clang (apple_support) on a Mac |

Whole applications (a stock Phoenix app, an Ash app on Postgres) are in
[`../e2e`](../e2e).
