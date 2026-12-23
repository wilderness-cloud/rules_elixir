# rules_elixir

First-class Elixir and Erlang for Bazel 9.3 and later, on Linux and macOS 15+
(amd64 and arm64). Bazel compiles, tests and releases your apps itself: no action runs a
Mix task. `mix.exs` and `mix.lock` stay the source of truth for dependencies,
and `iex -S mix` / `mix phx.server` still work for development.

Its module is `wilderness_rules_elixir`, because the Bazel Central Registry's
`rules_elixir` is a different project.

## Quick start

A Mix project with a `mix.lock` needs two Bazel files. These are
[`e2e/smoke`](e2e/smoke), which CI builds, tests and releases on every change.

```starlark
# MODULE.bazel
bazel_dep(name = "wilderness_rules_elixir", version = "…")  # the latest release

elixir = use_extension("@wilderness_rules_elixir//elixir:extensions.bzl", "elixir")
elixir.toolchain(
    otp_version = "29.1.2",
    # One per platform you build on or for: linux_{amd64,arm64} (builds.hex.pm's
    # builds.txt) and macos_{amd64,arm64} (erlef/otp_builds' builds/*.csv).
    otp_sha256 = {"linux_amd64": "…", "macos_arm64": "…"},
    elixir_version = "1.20.1",
    elixir_sha256 = "…",  # elixir-otp-29.zip
)
elixir.lock(name = "deps", lockfile = "//:mix.lock", mix_exs = "//:mix.exs")
use_repo(elixir, "deps", "elixir_toolchains")
register_toolchains("@elixir_toolchains//:all")
```

```starlark
# BUILD.bazel
load("@deps//:mix.bzl", "mix_project")

# config, hello, test, lock and iex from mix.exs, plus the release.
mix_project(release = True)
```

A release that isn't on the registry yet, such as 0.1.0, comes straight from
its GitHub release instead: its release notes give the `archive_override`,
with the archive's URL, `strip_prefix` and integrity.

`bazel test //...` runs ExUnit and checks the lock; `bazel run //:iex` opens
`iex -S mix` on the Bazel-built app; `bazel run //:release -- start` runs the
release, as `_build/prod/rel/hello/bin/hello start` would.

For shorter labels, name the repository `rules_elixir`. Every
`@wilderness_rules_elixir//` label in this README then reads
`@rules_elixir//`, in `load()`s and `--@…` flags alike:

```starlark
bazel_dep(name = "wilderness_rules_elixir", version = "…", repo_name = "rules_elixir")

elixir = use_extension("@rules_elixir//elixir:extensions.bzl", "elixir")
```

To use a commit that isn't released yet, override the module with it:

```starlark
bazel_dep(name = "wilderness_rules_elixir")
git_override(
    module_name = "wilderness_rules_elixir",
    remote = "https://github.com/wilderness-cloud/rules_elixir.git",
    commit = "…",
)
```

`mix_project` reads what it needs from mix.exs when the lock's repository is
fetched: the app's name, version and `application/0`, its `elixirc_paths` per
Mix env, its dependencies and custom Mix compilers. It also reads
`.formatter.exs`, and adds a `format` test and a `format_fix` target when
there is one (see [Formatting](#formatting)). Pass a target's attributes as a
dict to change it, or `False` to leave it out:

```starlark
mix_project(
    exclude = ["priv/static/assets/**"],  # what Mix tasks write into the tree
    release = {"app_priv": {":static": "static"}},
    test = {
        "ecto_repos": ["Shop.Repo"],
        # Read by the suite, on top of test/'s fixtures.
        "extra_data": ["Dockerfile", "//deploy:manifests"],
        "size": "medium",
    },
    warnings_as_errors = True,  # other arguments go to the app (elixir_app)
)
```

Each key replaces the default: `"data": [...]` is the test's whole data. The
defaults are what Mix would see: the test's `srcs` are the `*_test.exs` files
under the test paths, its `data` everything else there but `test_helper.exs`.
`extra_srcs`, `extra_data` and `extra_deps` add to the default list instead,
in any target's dict and among the app's arguments. Given both `data` and
`extra_data`, the extra entries add to your `data`. An entry already in the
list isn't added twice.

The `format` and `lock` tests are `size = "small"`; the `test` keeps Bazel's
default (`medium`), as suites vary. Set `size` in the dict to change either.

The rules it calls are public too (see API), for projects that don't follow
Mix's layout. [`examples/`](examples) uses them one by one.

A test's `env` names files by label, as a native test's does. The label goes
in the test's data:

```starlark
mix_project(
    test = {
        "extra_data": ["@multitool//tools/tailwindcss"],
        "env": {"MIX_TAILWIND_PATH": "$(rootpath @multitool//tools/tailwindcss)"},
    },
)
```

`$(rootpath)` and `$(rlocationpath)` (and their plural forms) expand to
absolute paths into the test's runfiles. A native test gets a relative path,
but here the test changes into the project directory before it runs, as
`mix test` runs in the project root, so a relative path would break.
`$(location)` and `$(execpath)` mean `$(rootpath)`: a test has no exec root.
The rest of a value is shell-expanded (`${TEST_TMPDIR}`). This holds for
`elixir_test`, `elixir_run_test` and `elixir_iex`. See
[`examples/env`](examples/env/BUILD.bazel).

### Path dependencies

A project can take another in the repository as a path dependency
(`{:bus, path: "../../packages/bus"}`). That one can have a `mix.lock`,
an `elixir.lock` and a `mix_project()` of its own, and be built and tested on
its own. The project Bazel builds, like the one `mix` runs in, is the *root*:
a test, a release, an iex target, a format test, or an app built on its own.
Only the root's config and lock apply, as under Mix:

- Inside the root, the path dependency compiles against the root's config.
  Its own `config/` plays no part.
- Its Hex deps are the root's lock's packages: one `phoenix_pubsub` in the
  graph, not one per lock.
- Built or tested on its own, it is the root, with its own config and lock.

`mix_project()` gives every target it declares `hub = <its lock's hub>` (and
`config` when there is one), so none of this needs setting by hand.
[`examples/path_deps`](examples/path_deps) has both sides.

If you also run Mix in the same tree, keep its output out of Bazel's view with
a `REPO.bazel`:

```starlark
ignore_directories(["_build", "deps"])
```

### Formatting

A project with a `.formatter.exs` gets two targets from `mix_project()`, on
the same formatter: Mix's own, with `import_deps` read from the Hex package
repos, plugins (such as `Phoenix.LiveView.HTMLFormatter`) built by Bazel, and
the project's config loaded first. Neither needs `mix deps.get`.

- `format` is `mix format --check-formatted` as a test. A failure shows Mix's
  diff and names the fix target.
- `format_fix` is `mix format`: `bazel run //apps/shop:format_fix`. It formats
  the files `format` checks, writes each at its place in the workspace, prints
  the ones it changed and exits 0. It is tagged manual, so `bazel build //...`
  skips it.

Both take their files from `.formatter.exs`'s `:inputs` (with `:excludes` and
`:subdirectories`), which `mix_project()` turns into a glob. Bazel globs again
whenever a directory's listing changes, so a new file is checked and fixed on
the next run, with no BUILD change. Files under `exclude` are in neither.

#### Every project at once

aspect_rules_lint's `format_multirun` can't run Elixir's formatter, as of
2.9.1 and 3.0.0. It takes one formatter per language from a fixed list
without Elixir, rejects any other attribute, and passes each formatter the
files it finds by extension. `format_fix` instead formats the files its own
`.formatter.exs` lists. A [rules_multirun](https://registry.bazel.build/modules/rules_multirun)
target at the root runs every project's fix in one command:

```starlark
# MODULE.bazel
bazel_dep(name = "rules_multirun", version = "0.14.0")
```

```starlark
# BUILD.bazel
load("@rules_multirun//:defs.bzl", "multirun")

multirun(
    name = "format",
    commands = [
        "//apps/admin:format_fix",
        "//apps/shop:format_fix",
        "//packages/bus:format_fix",
    ],
)
```

`bazel run //:format` then formats every project, one after another, which is
multirun's default. Running them in parallel (`jobs = 0`) is safe only when no
two projects' inputs overlap. `bazel query 'kind(elixir_format_fix, //...)'`
lists the targets to put in `commands`. Keep the other languages'
`format_multirun` as its own target.

## Differences from Mix

Bazel compiles each app in a sandbox, runs it from somewhere else, and builds
every target a pattern matches. Two things follow that Mix doesn't prepare
you for.

### Paths fixed at compile time

Under Mix, `__DIR__` and `__ENV__.file` name the source tree, which is still
there when the code runs. Under Bazel they name the compile action's sandbox
(`…/sandbox/linux-sandbox/<n>/execroot/_main/…`), which is gone by then. A
path built from them at compile time and used at runtime points nowhere:

```elixir
# Under Bazel, dir/0 names a directory deleted once the module compiled.
@migrations_dir Path.expand("../priv/repo/migrations", __DIR__)
def dir, do: @migrations_dir
```

Resolve the path when the code runs instead:

- **From the project root.** Tests, `elixir_run_test` and `elixir_iex` start
  in the project's directory, as `mix test` does, so
  `Path.expand("test/fixtures/order.json")` finds the same file under both.
  A test reads only what is in its runfiles: its `srcs`, its `data`, and
  what they depend on.
- **With `Application.app_dir/2`**, for anything under `priv/`:
  `Application.app_dir(:shop, "priv/repo/migrations")`. An app's `priv/`
  goes with it, into tests and releases alike.

Using `__DIR__` at compile time is fine: `@external_resource`, or an
attribute that holds a file's contents
(`File.read!(Path.join(__DIR__, "schema.json"))`), keeps nothing of the path.

When a compiled module keeps a sandbox path among its constants, the compile
warns, naming the module and the path, and links here. It doesn't fail the
build, since a path that's only ever shown in a message is harmless. Paths to
source files don't count (`__ENV__.file` kept as a location, as Ecto's query
expressions keep it), and nor does what only `__mix_recompile__?/0` uses
(`embed_templates` defines one), which only Mix calls. A beam with such a
path also differs on every compile, since the sandbox's number does, so
whatever depends on it misses the cache.

### `bazel test //...` builds more than the tests

`mix test` compiles for the test env alone. `bazel test //...` builds every
target the pattern matches, tests or not. With `mix_project()`, that is the
app and the release, which build for prod, beside the test, which builds the
app for test. Prod and test are two configurations, as they are two `_build`
directories under Mix, so every dependency compiles twice: once against the
prod config and once against the test config.

A job that only runs tests doesn't need the prod copy. To build only the
tests and what they need, add this to `.bazelrc`:

```
test --build_tests_only
```

`bazel build` doesn't read the `test` section, so `bazel build //...` and
releases are unaffected. `bazel test` and `bazel coverage` (which reads the
`test` section too) change in two ways:

- `bazel test //...` no longer checks that the app builds for prod, nor that
  the release builds. Build them in the job that ships them.
- `bazel coverage` skips the targets it's given that aren't tests, and an app
  no test covers joins the combined report (at 0%) only as such a target, as
  `//release:clock` does in [`examples/test.sh`](examples/test.sh). To keep
  those, add `coverage --nobuild_tests_only`.

## Bazel version

rules_elixir needs **Bazel 9.3.0 or later** (`bazel_compatibility` in
`MODULE.bazel`). Pin it in `.bazelversion`. This repository pins 9.3.3, and CI
also tests 9.3.0.

What the rules rely on, by release:

| Since | What it gives an Elixir build |
|---|---|
| 9.0 | Strict action environment by default: compiles and tests don't see the host's `PATH` or `LD_LIBRARY_PATH`. |
| 9.0 | `bazel coverage` writes one combined LCOV report by default (`bazel-out/_coverage/_coverage_report.dat`), with no `--combined_report` flag. |
| 9.0 | Copying tree artifacts out of the sandbox is up to 80% faster. Every application compiles to one. |
| 9.0 | Flag scopes. The Mix env, config and hub flags are `scope = "target"`, so exec-platform tools don't fork per app. The rules_elixir driver compiles once per workspace, not once per app and Mix env. |
| 9.0 | The repo contents cache. Hex packages, git deps and Elixir are marked reproducible, so each is fetched and inspected once per machine, then shared by every workspace. It lives under `--repository_cache`, and `--experimental_remote_repo_contents_cache` shares it through a remote cache. |
| 9.0 | `repository_ctx.execute` can unset variables. The package inspector runs without the shell's `ERL_*`, `MIX_*` and `HEX_*`, and git without `GIT_DIR`. |
| 9.0 | A missing toolchain fails with what to fix: register `@elixir_toolchains//:all`, or add the platform's OTP checksum. |
| 9.0 | Tests run in the `test` exec group, on a machine matching the target platform. The test's OTP, and the LCOV merger, come from that group too, so a Mac host with Linux remote executors runs Linux OTP. |
| 9.0 | Rules supply their own baseline coverage. Each instrumented app lists every line it could run, at 0, so an app no test touches shows at 0% in the combined report, not missing. |
| 9.0.1 | `fail(stack_trace = False)`. Mistakes in `MODULE.bazel`, `BUILD` files or `mix.lock` fail with the message alone, not a Starlark stack trace. `--force_starlark_stack_trace` brings it back. |
| 9.2 | A Bazel 9 regression that made tests with large runfiles burn CPU is fixed. A BEAM test's runfiles hold OTP and every dep. |
| 9.2 | External repos are no longer refetched under the hermetic Linux sandbox. Changing an environment variable no longer reloads them. A Hex hub is one repo per package. |
| 9.3 | `REPO.bazel`'s `ignore_directories()` ignores plain names like `_build`. Before 9.3, only patterns starting with a wildcard worked. |
| 9.3 | `Label.repo_root`, which the rules use. `Label.workspace_root` is deprecated and headed behind a flag. |
| 9.3 | Test targets build for a platform no executor matches. `bazel build --platforms=@wilderness_rules_elixir//elixir/platforms:linux_arm64_platform //...` cross-builds tests too. They run only where the platform matches. |
| 9.3.2 | An occasional hang while fetching external repos is fixed. Hex hubs, with one repo per package, make that hang more likely, so prefer 9.3.2 or later. |

## Examples and end-to-end apps

[`examples/`](examples) is one workspace with a package per feature: a
plain app with doctests, an Erlang app with leex/yecc, Hex deps with a
format and lock check, config per Mix env and `config/runtime.exs`, a
release, and path deps. It names the module with `repo_name = "rules_elixir"`,
so its labels read `@rules_elixir//`.

[`e2e/`](e2e) holds whole projects, each its own workspace, as a user's
repository would be, under the module's own name. The generated code in each
is left as its generator wrote it.

| Workspace | What it proves |
|---|---|
| [`e2e/smoke`](e2e/smoke) | The quick start above, verbatim |
| [`e2e/phoenix`](e2e/phoenix) | Stock `mix phx.new --database sqlite3` (1.8): tests, format and lock checks, `format_fix` restoring a scrambled HEEx template and router, esbuild/Tailwind/daisyUI assets, `phx.digest`, a release that boots and serves them, an arm64 cross-build with exqlite's precompiled arm64 NIF |
| [`e2e/ash`](e2e/ash) | `mix igniter.new --install ash,ash_postgres` with a generated resource and migrations, tested against a Postgres that each test run starts on a port of its own (`test_service`) |

## API

| Symbol | Purpose |
|---|---|
| `elixir.toolchain` | Prebuilt OTP (builds.hex.pm on Linux, erlef/otp_builds on macOS 15+) and precompiled Elixir, pinned and relocatable. Registers two toolchain types: `toolchain_type` (compiles, resolved against the exec platform) and `runtime_toolchain_type` (the OTP a release ships, resolved against the target, so arm64 releases build on amd64) |
| `elixir.lock` | A `mix.lock` → `@<name>` hub of Hex/git package repos, BUILD files generated from each package's mix.exs/rebar.config |
| `@<name>//:mix.bzl` | With `elixir.lock(mix_exs = …)`: `mix_project()`, the project's config, app, test, format, format_fix, lock, iex and (on request) release targets from mix.exs and .formatter.exs, each with `hub = "<name>"`; and `mix_deps()` and `mix_build_deps()`, the deps mix.exs declares per Mix env, for hand-written targets. Hex deps are `@elixir_deps//<name>:<pkg>`: the root's lock's package, this lock's when the root sets no `hub` |
| `elixir.override` | Per-package: `native` (`"precompiled"`, `"source"` or `"skip"`), `extra_priv`, `build_file`, `patches`, `compile_env`, `extra_deps`. A `build_file` loads from `@wilderness_rules_elixir//`, even with `repo_name = "rules_elixir"`: it's evaluated in the package's repository, not yours |
| `elixir_app` / `erlang_app` | Compile one OTP application → `ErlangAppInfo` (lib dir tree). Records `compile_env` in the `.app`; beams are reproducible (no sandbox paths); `strict_deps` (default) fails on drift from `mix.exs`. `config` and `hub` apply when it is the root (built on its own); under another root, that root's do. `dep_env` compiles it as Mix compiles a dependency: `Mix.env()` is `:prod` (or the dep's `env:`) under the project's config. Generated Hex and git packages set it; a path dep's BUILD file can |
| `elixir_config` | `config/*.exs` as compile-time config |
| `elixir_test` | ExUnit as a Bazel test (JUnit XML, sharding, `--test_filter`, services, Ecto setup, `env` with `$(rootpath)` as absolute paths); `bazel coverage` writes LCOV (cover-compiled from debug info, `test_coverage[:ignore_modules]` honoured) |
| `elixir_run_test` | `mix run [--no-start] -e '…'` as a test, e.g. an architecture check from a precommit alias |
| `elixir_format_test` | `mix format --check-formatted` via `Mix.Tasks.Format.formatter_for_file/2` (`import_deps` from Hex package repos, plugins from Bazel-built apps) |
| `elixir_format_fix` | `bazel run` → `mix format`: the same attributes and formatter as `elixir_format_test`, writing the files it checks back into the workspace |
| `mix_lock_test` | `mix deps.unlock --unused` as a check, over the hub's `:graph` with Mix's converge semantics |
| `elixir_iex` | `bazel run` → `iex -S mix` on the Bazel-built closure |
| `test_service` | A process started per test (free or fixed ports, readiness, exported env) |
| `elixir_release` | `mix release`'s output, assembled with Mix.Release's public functions |
| `@wilderness_rules_elixir//phoenix:defs.bzl` | `phoenix_assets` (esbuild/tailwind), `phoenix_digest` (phx.digest) |
| `@elixir_deps//:<pkg>` | Lock-agnostic alias for hand-written shared libraries: the root's `hub`'s package, or the first lock (by name) that has it when the root sets none. `@elixir_deps//<hub>:<pkg>`, which `mix.bzl` uses, falls back to `<hub>`'s own |
| `//elixir/settings:{env,config,hub}` | Mix env, compile-time config, active lock: set by the root's transition, kept by everything under it |

## Design

- **One action per OTP application.** Elixir resolves macros, structs and
  protocols across an app in one pass, so per-module actions would re-expand
  the same macros in every action.
- **Config is a configuration.** Mix compiles deps inside the root project's
  config. The root target (the outermost test, release, iex, format test or
  app) transitions its graph to its config, lock and Mix env, giving one
  configuration per root, as each Mix project gets one `_build`. Apps under
  it keep the root's, so a path dependency's own config or lock never forks
  the graph.
- **Mix as a library, never as a build tool.** Mix's modules are used as
  libraries: `Config.Reader`, `Mix.Project` state for compile-time callers,
  the custom-compiler protocol (`after_compiler`), and `Mix.Release`'s
  assembly functions. `deps.get`, `compile` and `release` never run.
- **NIFs by shape, not by package.** A package can't fetch or build its NIF
  while it compiles, so rules_elixir reads what it declares and provides the
  NIF itself. By default that's the artifact the package publishes for the
  target platform (cc_precompiler, rustler_precompiled), pinned by the
  checksum file it ships, at the highest NIF version the toolchain's OTP
  loads, as Mix fetches by default. Each platform's artifact is a
  repository of its own (`<hub>__<app>__nif_<platform>`), which the
  package selects on the target platform: a build downloads only the NIFs
  of the platforms it builds for. A package that publishes none, or none
  for that platform, or forces a build (`make_force_build`, a `-dev`
  version) has its own Makefile run (elixir_make), with the workspace's C
  toolchain and a pinned GNU make: for any Linux target from any host, and
  for macOS on a Mac. Anything else (cargo, rebar3 hooks or the port
  compiler) fails at fetch time, naming the package and the override that
  fixes it; a platform a package has no NIF for fails only when you build
  for it. `elixir.override(native = "source")` builds a NIF from source
  even when one is published. See [`examples/nifs`](examples/nifs/BUILD.bazel).
- **No host leakage.** Actions get no HOME, no `~/.mix`, no Hex cache and no
  host OpenSSL, and inspecting a package sees nothing of your shell but PATH.
  Everything Elixir and Erlang compiles read is a declared input. A
  Makefile, like a genrule, runs on the host's shell and coreutils, and
  whatever it calls besides the C toolchain and make (on macOS, Xcode's
  `make`, as Apple publishes none to pin).

## Testing the rules

CI runs `bazel test //...` in each workspace: this one (Starlark unit tests
under [`elixir/test`](elixir/test)), `examples/` and every `e2e/*`. A
workspace's `test.sh`, if it has one, runs next, for what a test target can't
check from inside the sandbox: booting a release, coverage reports,
cross-builds and `bazel run //:format_fix` writing into the tree. Linux runs
on every change. macOS runs on a branch whose name contains `macos`, or on
request from the Actions tab. The root and `e2e/smoke` also run on the
minimum Bazel, 9.3.0.

`tests/driver/run.sh` exercises the driver (the Elixir program behind every
action and test) without Bazel, in under 30s. It compiles the driver with
`--warnings-as-errors`, then runs compile, test, run, format, format_fix, lock
and the IEx entry against a fixture app from fake sandbox execroots, plus the
script behind `mix.bzl`. Each command is
checked for both outcomes: it passes on good input, and fails on the input it
exists to catch (drift, a failing test, an unformatted file, an orphaned lock
entry). format_fix is checked to rewrite the workspace's copy of a file, not
the runfiles', and to leave formatted files untouched. It also checks that
output is byte-identical across sandboxes, that
compiling leaves nothing in the temp directory, which macOS's sandbox shares
between actions, and that only a module keeping a sandbox path for runtime
gets the warning about it.

```sh
mise run driver
```

The fixture keeps `mix.exs.fixture` / `mix.lock.fixture` under those names so
editors and Dependabot don't treat it as a real project.

## License

rules_elixir is licensed under the Apache License 2.0. See [`LICENSE`](LICENSE).
