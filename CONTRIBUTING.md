# Contributing

Thanks for helping. Bug reports and pull requests are welcome. For a
security problem, see [SECURITY.md](SECURITY.md) instead.

## Tools

[`mise.toml`](mise.toml) pins what the checks below run on: Bazel (through
bazelisk, which reads each workspace's `.bazelversion`), buildifier, and the
Elixir and OTP that the driver self-test uses. `mise install` installs them.
Bazel builds fetch their own OTP and Elixir.

## Checks

CI ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) runs all of these
on every pull request. Run the ones your change touches before you push.

1. **Starlark formatting and lint.** CI runs
   `git ls-files -z '*.bzl' '*.bazel' | xargs -0 buildifier -mode=check`.
   `mise run format` fixes what it reports.
2. **The driver self-test.** `tests/driver/run.sh` (or `mise run driver`)
   compiles the driver (the Elixir program behind every action and test) and
   runs each of its commands against a fixture app, without Bazel. It takes
   under 30 seconds and needs mise's Elixir and OTP on `PATH`. Change the
   driver under `elixir/private/driver/`, and this is the quickest check.
3. **The rules and their unit tests.** `bazel test //...` at the root runs
   the Starlark unit tests under [`elixir/test`](elixir/test).
4. **Every workspace.** [`examples/`](examples) and each `e2e/*` is a Bazel
   workspace of its own, which uses the rules through `local_path_override`
   as a user's repository would. In each, run `bazel test //...`, then its
   `test.sh` if it has one, for what a test can't check from inside the
   sandbox (booting a release, coverage, cross-builds):

   | Workspace | Run in it |
   |---|---|
   | `examples` | `bazel test //... && ./test.sh` |
   | `e2e/smoke` | `bazel test //... && ./test.sh` |
   | `e2e/phoenix` | `bazel test //... && ./test.sh` |
   | `e2e/ash` | `bazel test //...` |

   e2e/ash starts its own Postgres per test run, so it needs none on the host.
5. **The minimum Bazel.** CI also runs the root and `e2e/smoke` on Bazel
   9.3.0, the minimum `MODULE.bazel` declares:
   `env USE_BAZEL_VERSION=9.3.0 bazel test //...`.
6. **The release archive.** CI's `release` job builds the archive a release
   would ship, then runs `e2e/smoke` from it, as the Bazel Central Registry
   does. [`.gitattributes`](.gitattributes) leaves `examples/`, `tests/`,
   `e2e/phoenix` and `e2e/ash` out of it. A file a user's build reads must
   not live there.

CI passes `--config=ci`, which only changes how output is shown
([`tools/preset.bazelrc`](tools/preset.bazelrc)).

### macOS

The workspaces run on macOS only on a branch whose name contains `macos`, or
when a maintainer dispatches CI with the `macos` box ticked, because macOS
runner minutes cost ten times as much. If your change could behave
differently on a Mac (toolchains, OTP or Elixir downloads, NIFs, the C
toolchain, sandboxing, paths), put `macos` in the branch name, for example
`fix/macos-nif-env`, so that CI tests it there.

## Commit messages

Commits and pull request titles follow
[Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/):
`type(optional scope): summary`, with a type such as `feat`, `fix`, `docs`,
`test`, `ci`, `build`, `refactor`, `perf` or `chore`. Mark a breaking change
with `!` after the type (`feat!: ...`) or a `BREAKING CHANGE:` footer.

Pull requests are squash-merged, so the title becomes the commit on `main`.
Give it the same form.

## Using your checkout from another workspace

Point a workspace at your clone instead of a release:

```starlark
# MODULE.bazel
local_path_override(
    module_name = "wilderness_rules_elixir",
    path = "../rules_elixir",
)
```

or, without editing `MODULE.bazel`, pass
`--override_module=wilderness_rules_elixir=/path/to/rules_elixir`.

## Releasing

Maintainers release by pushing a `vX.Y.Z` tag on `main`.
[`release.yaml`](.github/workflows/release.yaml) then tests the tag, builds
the archive and notes, and opens a draft GitHub release.
[`publish.yaml`](.github/workflows/publish.yaml) opens the Bazel Central
Registry's pull request as a draft, and the GitHub release is published. A
maintainer listed in [`.bcr/metadata.template.json`](.bcr/metadata.template.json)
approves the registry's pull request by marking it ready for review.
