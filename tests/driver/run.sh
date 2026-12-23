#!/usr/bin/env bash
# Self-test for the rules_elixir driver, without Bazel.
#
# Compiles the driver (elixirc --warnings-as-errors), then runs every command
# the rules' actions and tests hand it against the demo fixture. Each run
# happens from a fake sandbox execroot, laid out as Bazel lays one out:
#
#   compile     beams + .app; compile_env recorded; build-only deps kept out
#               of the release; byte-identical output from two sandboxes;
#               nothing left in the temp dir; a dependency compiles in its own
#               Mix env under the parent's config; a path in its environment
#               (a precompiled NIF's cache) resolves from its directory; a
#               module keeping a sandbox path for runtime warns, and nothing
#               else does
#   strict_deps BUILD deps that disagree with mix.exs fail, with the fix
#   project     the deps mix.exs declares, per env, as the hub's mix.bzl gets
#               them (the repository rule's script, not the driver)
#   inspect     what a fetched package's NIF needs: precompiled artifacts
#               (cc_precompiler, rustler_precompiled) or how it builds
#               (elixir_make, cargo) — the package repos' script
#   test        ExUnit passes and fails as it should; tag filters; a broken
#               test file fails; LCOV coverage with ignore_modules honoured;
#               config :logger applies once the app starts (not under no_start)
#   run         elixir_run_test passes, and fails on Mix.raise; config :logger
#               applies when it starts the app
#   format      elixir_format_test passes, catches an unformatted file, and
#               loads the project's config first
#   format_fix  elixir_format_fix rewrites unformatted files in the workspace
#               (not the runfiles), leaves formatted ones untouched, and
#               exits 0; a file that won't parse fails it, named
#   lock        mix_lock_test passes, and catches an orphaned lock entry
#   iex         elixir_iex opens a shell on the built app, config :logger
#               applied
#
# It takes seconds and needs the Elixir and OTP in mise.toml on PATH:
#
#   mise run driver
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
driver="$here/../../elixir/private/driver"
work="$(mktemp -d "${TMPDIR:-/tmp}/rules_elixir_driver.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# As the toolchain's env: a UTF-8 locale the platform is sure to have.
if [ "$(uname)" = Darwin ]; then export LANG=en_US.UTF-8; else export LANG=C.UTF-8; fi

failures=0
check() { # check <description> <command...>: passes when the command succeeds
  local what="$1"
  shift
  if "$@" >"$work/last.log" 2>&1; then
    printf '  ok    %s\n' "$what"
  else
    printf '  FAIL  %s\n' "$what"
    sed 's/^/        | /' "$work/last.log" | tail -30
    failures=$((failures + 1))
  fi
}
fails() { ! "$@"; }                         # the command must fail
says() { local text="$1"; shift; "$@" 2>&1 | tee /dev/stderr | grep -qF -- "$text"; }
fails_saying() { local text="$1"; shift; local out; out="$("$@" 2>&1)" && return 1; printf '%s\n' "$out"; grep -qF -- "$text" <<<"$out"; }
silent() { local out; out="$("$@" 2>&1)" || { printf '%s\n' "$out"; return 1; }; [ -z "$out" ] || { printf 'said:\n%s\n' "$out"; return 1; }; }
keep() { local log="$1"; shift; "$@" >"$log" 2>&1; local status=$?; cat "$log"; return "$status"; } # keep <log> <command...>
mentions() { local log="$1" text; shift; for text; do grep -qF -- "$text" "$log" || { cat "$log"; printf 'missing: %s\n' "$text"; return 1; }; done; }

echo "rules_elixir driver self-test ($(elixir --short-version 2>/dev/null || echo 'elixir not on PATH'))"
mkdir -p "$work/driver_ebin"
check "driver compiles with --warnings-as-errors" \
  elixirc --warnings-as-errors -o "$work/driver_ebin" "$driver"/*.ex
[ "$failures" -eq 0 ] || exit 1

# ── Fixture ─────────────────────────────────────────────────────────────────
out="bazel-out/k8-fastbuild/bin/apps/demo/demo.beam/demo"
dep_out="bazel-out/k8-fastbuild/bin/external/env_dep/env_dep.beam/env_dep"

# sandbox <n>: a fake execroot (…/sandbox/<n>/execroot/_main) holding the demo
# app at apps/demo plus every spec and the lock's graph.
sandbox() {
  local root="$work/sandbox/$1/execroot/_main"
  mkdir -p "$root/apps" "$root/graph"
  cp -R "$here/demo" "$root/apps/demo"
  mv "$root/apps/demo/mix.exs.fixture" "$root/apps/demo/mix.exs"
  mv "$root/apps/demo/mix.lock.fixture" "$root/apps/demo/mix.lock"
  mv "$root/apps/demo/broken_test.exs.txt" "$root/broken_test.exs"

  local common='"app": "demo", "project_dir": "apps/demo", "mix_exs": "apps/demo/mix.exs", "env_vars": {}'
  compile_spec() { # compile_spec <deps_apps> <build_deps_apps> [<erlc_opts_etf>] [<priv pairs>]
    printf '{%s, "version": "0.1.0", "language": "elixir", "out": "%s", "code_paths": [],
      "elixir_srcs": ["apps/demo/lib/demo.ex"], "erlang_srcs": ["apps/demo/src/demo_erl.erl"],
      "leex_srcs": ["apps/demo/src/demo_lexer.xrl"], "yecc_srcs": ["apps/demo/src/demo_parser.yrl"], "include_dirs": [], "app_src": null, "mix_env": "prod",
      "erlc_opts_etf": "%s", "elixirc_opts_etf": "", "app_spec_etf": "", "mod": "",
      "extra_applications": ["logger"], "included_applications": [], "deps_apps": %s,
      "build_deps_apps": %s, "strict_deps": true, "optional_deps_apps": [], "priv": %s,
      "include_files": [], "config": {"entry": "apps/demo/config/config.exs", "env": "prod"},
      "warnings_as_errors": true, "mix_compilers": []}' "$common" "$out" "${3:-}" "$1" "$2" "${4:-[]}"
  }
  compile_spec '["jason"]' '["esbuild"]' >"$root/compile.json"
  compile_spec '["esbuild"]' '[]' >"$root/compile_drift.json"
  # erlc_options: [] (Mix's default; "g2o=" is []'s ETF).
  compile_spec '["jason"]' '["esbuild"]' 'g2o=' >"$root/compile_erlc_opts.json"
  # priv/: a file renamed, and a directory (nif_make's tree artifact) merged
  # in. The sandbox has a tree artifact's files as symlinks to the real ones.
  mkdir -p "$root/bazel-out/k8-fastbuild/bin/native/sub" "$work/real_native/$1"
  printf 'nif\n' >"$work/real_native/$1/demo_nif.so"
  printf 'data\n' >"$work/real_native/$1/data.txt"
  ln -s "$work/real_native/$1/demo_nif.so" "$root/bazel-out/k8-fastbuild/bin/native/demo_nif.so"
  ln -s "$work/real_native/$1/data.txt" "$root/bazel-out/k8-fastbuild/bin/native/sub/data.txt"
  compile_spec '["jason"]' '["esbuild"]' '' \
    '[["bazel-out/k8-fastbuild/bin/native", "."], ["apps/demo/mix.exs", "renamed.exs"]]' >"$root/compile_priv.json"

  # A Hex package under a project built for test, as beam_app's spec has it
  # with dep_env = "prod".
  mkdir -p "$root/deps"
  cp -R "$here/env_dep" "$root/deps/env_dep"
  env_dep_spec() { # env_dep_spec [<more members>]
    printf '{"app": "env_dep", "version": "0.1.0", "language": "elixir", "project_dir": "deps/env_dep",
      "out": "%s", "code_paths": [], "elixir_srcs": ["deps/env_dep/lib/env_dep.ex"], "erlang_srcs": [],
      "leex_srcs": [], "yecc_srcs": [], "include_dirs": [], "app_src": null, "mix_exs": null,
      "mix_env": "prod", "parent_env": "test", "erlc_opts_etf": "", "elixirc_opts_etf": "",
      "app_spec_etf": "", "mod": "", "extra_applications": [], "included_applications": [],
      "deps_apps": [], "build_deps_apps": [], "strict_deps": false, "optional_deps_apps": [],
      "priv": [], "include_files": [], "config": {"entry": "deps/env_dep/config/config.exs", "env": "test"},
      "warnings_as_errors": true, "mix_compilers": [], "env_vars": {}%s}' "$dep_out" "${1:-}"
  }
  env_dep_spec >"$root/env_dep.json"
  # A variable naming a sibling repository's directory (a precompiled NIF's
  # cache), execroot-relative, as beam_app's spec has it.
  mkdir -p "$root/deps/nif_cache"
  env_dep_spec ', "env_paths": {"ENV_DEP_CACHE": "deps/nif_cache"}' >"$root/env_dep_paths.json"

  # Compile-time paths (tests/driver/paths): a module that reads one when it
  # runs, and one that only seems to. warnings_as_errors, which the warning
  # about the first mustn't trip.
  cp -R "$here/paths" "$root/apps/paths"
  local name
  for name in migrations quiet; do
    printf '{"app": "paths", "version": "0.1.0", "language": "elixir", "project_dir": "apps/paths",
      "out": "bazel-out/k8-fastbuild/bin/apps/paths/%s.beam/paths", "code_paths": [],
      "elixir_srcs": ["apps/paths/lib/%s.ex"], "erlang_srcs": [], "leex_srcs": [], "yecc_srcs": [],
      "include_dirs": [], "app_src": null, "mix_exs": null, "mix_env": "prod", "erlc_opts_etf": "",
      "elixirc_opts_etf": "", "app_spec_etf": "", "mod": "", "extra_applications": [],
      "included_applications": [], "deps_apps": [], "build_deps_apps": [], "strict_deps": false,
      "optional_deps_apps": [], "priv": [], "include_files": [], "config": null,
      "warnings_as_errors": true, "mix_compilers": [], "env_vars": {}}' "$name" "$name" >"$root/paths_$name.json"
  done

  local beam='"mix_env": "test", "consolidated": null, "code_paths": ["'"$out"'/ebin"],
    "config": {"entry": "apps/demo/config/config.exs", "env": "test"},
    "runtime_config": "apps/demo/config/runtime.exs"'
  test_spec() { # test_spec <test_files>
    printf '{%s, %s, "test_files": %s, "test_helper": "apps/demo/test/test_helper.exs",
      "no_start": true, "ecto_repos": [], "allow_empty": false,
      "coverage_ebins": ["%s/ebin"]}' "$common" "$beam" "$1" "$out"
  }
  test_spec '["apps/demo/test/demo_test.exs"]' >"$root/test.json"
  test_spec '["apps/demo/test/demo_test.exs", "apps/demo/test/broken_test.exs"]' >"$root/test_broken.json"

  printf '{%s, %s, "start": false, "expr": "{:ok, mods} = :application.get_key(:demo, :modules); 5 = length(mods); {:ok, toks, _} = :demo_lexer.string(~c\\"1 + 41\\"); {:ok, 42} = :demo_parser.parse(toks); \\"local\\" = Application.fetch_env!(:demo, :region)"}' \
    "$common" "$beam" >"$root/run_ok.json"
  printf '{%s, %s, "start": false, "expr": "Mix.raise(\\"seam crossed\\")"}' "$common" "$beam" >"$root/run_bad.json"
  printf '{%s, %s, "start": false, "expr": "e = Application.fetch_env!(:demo, Demo.Endpoint); :kept = e[:render_errors]; :loopback = e[:http][:ip]; 4000 = e[:http][:port]"}' \
    "$common" "$beam" >"$root/run_merge.json"
  printf '{%s, %s, "start": false}' "$common" "$beam" >"$root/iex.json"

  # An app needing nothing but :logger, as elixir_app writes one with
  # extra_applications: [:logger], so it can start. Its config sets Logger's
  # level, default handler and formatter (config/logger.exs).
  mkdir -p "$root/logged/ebin"
  printf '{application,logged,[{description,"logged"},{vsn,"0.1.0"},{modules,[]},{registered,[]},{applications,[kernel,stdlib,elixir,logger]}]}.\n' \
    >"$root/logged/ebin/logged.app"
  local logged='"app": "logged", "project_dir": "apps/demo", "mix_exs": null, "mix_env": "test",
    "consolidated": null, "code_paths": ["logged/ebin"], "runtime_config": null,
    "config": {"entry": "apps/demo/config/logger.exs", "env": "test"}'
  local logger_test='"test_files": ["apps/demo/test/logger_test.exs"], "test_helper": "apps/demo/test/test_helper.exs",
    "ecto_repos": [], "allow_empty": false, "coverage_ebins": []'
  printf '{%s, %s, "no_start": false, "env_vars": {"APP_STARTED": "true"}}' "$logged" "$logger_test" >"$root/test_logger.json"
  printf '{%s, %s, "no_start": true, "env_vars": {"APP_STARTED": "false"}}' "$logged" "$logger_test" >"$root/test_logger_no_start.json"
  printf '{%s, "env_vars": {}, "start": true, "expr": "%s"}' "$logged" \
    ':warning = Logger.level(); {:ok, %{level: :error}} = :logger.get_handler_config(:default)' >"$root/run_logger.json"
  printf '{%s, "env_vars": {}, "start": false, "expr": "%s"}' "$logged" ':debug = Logger.level()' >"$root/run_logger_no_start.json"
  printf '{%s, "env_vars": {}, "start": true}' "$logged" >"$root/iex_logger.json"

  printf '{"ebin": "%s/ebin", "sources": ["apps/demo/lib/demo.ex", "apps/demo/src/demo_erl.erl"],
    "mix_exs": "apps/demo/mix.exs", "mix_env": "test", "out": "baseline.dat"}' "$out" >"$root/baseline.json"

  printf '{"project_dir": "apps/demo", "mix_exs": "apps/demo/mix.exs", "code_paths": [], "deps_paths": {}}' \
    >"$root/format.json"

  # As each package repo's rules_elixir.json would say (fixture mix.lock).
  local app deps
  while read -r app deps; do
    printf '{"app": "%s", "deps": %s, "optional": []}' "$app" "$deps" >"$root/graph/$app.json"
  done <<'GRAPH'
cc_precompiler ["elixir_make"]
elixir_make []
esbuild ["jason"]
fine []
heroicons []
jason []
lazy_html ["cc_precompiler", "elixir_make", "fine"]
GRAPH
  local graph
  graph="$(cd "$root" && printf '"%s",' graph/*.json)"
  printf '{"project_dir": "apps/demo", "mix_exs": "apps/demo/mix.exs", "lockfile": "apps/demo/mix.lock", "graph": [%s], "path_deps": []}' \
    "${graph%,}" >"$root/lock.json"

  echo "$root"
}

# drive <execroot> <command> <spec> [args...]: what the action's erl runs.
drive() {
  local root="$1"
  shift
  (cd "$root" && elixir -pa "$work/driver_ebin" "$driver/run.exs" "$@")
}
with_tmp() { (export TMPDIR="$1" && shift && "$@"); }

s1="$(sandbox 1)"
s2="$(sandbox 2)"

# ── compile ─────────────────────────────────────────────────────────────────
echo "compile"
# Compiling may leave nothing in the temp dir, nor read what is there: macOS's
# sandbox shares it between actions.
shared_tmp="$work/shared_tmp"
mkdir -p "$shared_tmp"
check "compiles Elixir, Erlang, yecc and leex sources (sandbox 1)" \
  with_tmp "$shared_tmp" drive "$s1" compile compile.json
check "compiles Elixir, Erlang, yecc and leex sources (sandbox 2)" \
  with_tmp "$shared_tmp" drive "$s2" compile compile.json
check "leaves nothing in the temp dir" test -z "$(ls -A "$shared_tmp")"
check "leaves nothing beside its output" test "$(ls "$s1/$(dirname "$out")")" = demo
check "output is byte-identical across sandboxes" diff -r "$s1/$out" "$s2/$out"
# Both sandboxes share $work, so the diff alone wouldn't see it leak.
check "no execroot path leaks into the beams" fails grep -rqF "$work" "$s1/$out/ebin"
# Debug info holds struct defaults (Plug.Conn's %Unfetched{}); structs aren't
# Enumerable, so the scrub must take maps apart without Enum.
check "path scrub keeps structs intact, nested ones too" \
  elixir -pa "$work/driver_ebin" -e '
    dirty = %URI{path: "/s/1/execroot/_main/a.ex", query: %{k: %URI{host: ~c"/s/execroot/_main/b"}}}
    %URI{path: "a.ex", query: %{k: %URI{host: ~c"b"}}} = RulesElixir.Reproducible.scrub(dirty)'
check ".app records compile_env reads" grep -qF "compile_env" "$s1/$out/ebin/demo.app"
check ".app lists runtime deps (jason)" grep -qF "jason" "$s1/$out/ebin/demo.app"
check ".app leaves build-only deps out (esbuild)" fails grep -qF "esbuild" "$s1/$out/ebin/demo.app"
check "BUILD deps drifting from mix.exs fail with the fix" \
  fails_saying "jason is a dependency in mix.exs but missing" drive "$s2" compile compile_drift.json
check "compiles a dependency under a test project" drive "$s1" compile env_dep.json
# As `MIX_ENV=test mix test` compiles it: Mix.env() is the dependency's own
# (:prod), the MIX_ENV variable and the config are the project's.
check "a dependency sees Mix.env() :prod, MIX_ENV=test and config_env() :test" \
  elixir -pa "$s1/$dep_out/ebin" -e '{:prod, "test", :test} = EnvDep.seen()'
s_paths="$(sandbox paths)"
check "compiles with a variable naming a path (env_paths)" drive "$s_paths" compile env_dep_paths.json
check "the path still names its directory from the package's, where the compile runs" \
  elixir -pa "$s_paths/$dep_out/ebin" -e 'true = EnvDep.cache_found()'
# Mix adds :debug_info to the project's erlc_options, [] by default. (Fresh
# sandboxes: compiling over existing beams warns, and warnings are errors.)
s_erlc="$(sandbox erlc)"
check "compiles with erlc_options: []" drive "$s_erlc" compile compile_erlc_opts.json
check "Erlang modules keep debug info under erlc_options: [], as Mix's do" \
  elixir -e "{:ok, {_, [debug_info: {:debug_info_v1, _, {code, _}}]}} = :beam_lib.chunks(~c\"$s_erlc/$out/ebin/demo_erl.beam\", [:debug_info]); true = is_list(code)"
s_priv="$(sandbox priv)"
check "compiles with a directory among priv's sources" drive "$s_priv" compile compile_priv.json
check "a priv directory's contents merge into priv/, beside a renamed file" \
  test -f "$s_priv/$out/priv/demo_nif.so" -a -f "$s_priv/$out/priv/sub/data.txt" -a -f "$s_priv/$out/priv/renamed.exs"
check "files, not the sandbox's symlinks, land in priv/" \
  test ! -L "$s_priv/$out/priv/demo_nif.so" -a ! -L "$s_priv/$out/priv/sub/data.txt"
# A path into the sandbox among a beam's literals is gone when the code runs.
s_quiet="$(sandbox quiet)"
check "an app with no such path compiles with no output" silent drive "$s_quiet" compile compile.json
check "a module keeping its compile-time __DIR__ compiles, with a warning (not an error)" \
  keep "$work/paths.log" drive "$s1" compile paths_migrations.json
check "the warning names the module, the path and the README section" \
  mentions "$work/paths.log" "Paths.Migrations keeps a path into the compile sandbox" \
  "/execroot/_main/apps/paths/priv/repo/migrations" "rules_elixir#paths-fixed-at-compile-time"
check "paths that aren't runtime inputs don't warn (Logger, __ENV__.file, __mix_recompile__?)" \
  silent drive "$s1" compile paths_quiet.json

# ── project ─────────────────────────────────────────────────────────────────
echo "project"
project="$work/project"
mkdir -p "$project"
project_exs() { elixir "$driver/../hex/project.exs" "$driver/mix_deps.ex" "$project/mix.exs" "$project/out.json" "$@"; }
# facts <elixir assertions on `out`, the decoded JSON>: passes unless they raise.
facts() { elixir -e "out = \"$project/out.json\" |> File.read!() |> JSON.decode!(); $1"; }
# declares <env> <deps> <build_deps>: names, space-separated, in order.
declares() {
  elixir -e '
    [out, env, deps, build] = System.argv()
    got = out |> File.read!() |> JSON.decode!() |> Map.fetch!(env)
    names = fn key -> Enum.map_join(got[key], " ", & &1["name"]) end
    IO.puts("#{env}: deps [#{names.("deps")}], build_deps [#{names.("build_deps")}]")
    if {names.("deps"), names.("build_deps")} != {deps, build}, do: System.halt(1)
  ' "$project/out.json" "$@"
}
cat >"$project/mix.exs" <<'MIX'
defmodule EnvDeps.MixProject do
  use Mix.Project
  @env Mix.env()

  def project do
    [
      app: :env_deps,
      version: "0.1.0",
      elixirc_paths: if(@env == :test, do: ["lib", "test/support"], else: ["lib"]),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      deps: deps(@env)
    ]
  end

  def application, do: [mod: {EnvDeps.Application, []}, extra_applications: [:logger]]

  defp deps(:dev), do: [{:only_in_dev, "~> 1.0"} | deps(:other)]

  defp deps(_env) do
    [
      {:jason, "~> 1.0"},
      {:lazy_html, "~> 0.1", only: :test},
      {:esbuild, "~> 0.1", runtime: Mix.env() == :dev},
      {:heroicons, github: "tailwindlabs/heroicons", app: false, compile: false},
      {:shared, path: "../../packages/shared"}
    ]
  end
end
MIX
check "evaluates mix.exs in every env" project_exs
check "dev deps, including a module attribute's" declares dev "esbuild jason only_in_dev shared" ""
check "test deps (only: :test; runtime: false)" declares test "jason lazy_html shared" "esbuild"
check "prod deps" declares prod "jason shared" "esbuild"
check "path deps keep their path" grep -qF '"path":"../../packages/shared"' "$project/out.json"
# What mix_project builds the app from.
check "project facts: app, version, test/support only under test, custom compilers" facts '
  %{"app" => "env_deps", "version" => "0.1.0", "elixirc_paths" => ["lib"], "test_paths" => ["test"],
    "compilers" => ["phoenix_live_view"]} = out["dev"]["project"]
  %{"elixirc_paths" => ["lib", "test/support"]} = out["test"]["project"]
  nil = out["formatter"]'
check "application/0 as ETF, as the driver reads it" facts '
  [mod: {EnvDeps.Application, []}, extra_applications: [:logger]] =
    out["prod"]["project"]["app_spec_etf"] |> Base.decode64!() |> :erlang.binary_to_term()'
cat >"$project/.formatter.exs" <<'FMT'
[
  import_deps: [:jason],
  plugins: [Some.Plugin],
  subdirectories: ["priv/*/migrations"],
  inputs: ["{mix,.formatter}.exs", "*.{heex,ex}", "{config,lib}/**/*.{ex,exs}", "lib/**.ex",
           "../outside/*.ex", "/abs/*.ex", "src/file?.erl", "./test/[ab]_x.exs"]
]
FMT
check "evaluates .formatter.exs too" project_exs "$project/.formatter.exs"
# Braces expanded; ?, [..] and a ** inside a segment widened to what Bazel's
# glob takes; patterns leaving the project dropped; subdirectories' own
# .formatter.exs and files added.
check ".formatter.exs inputs as Bazel globs, import_deps, plugins" facts '
  %{"import_deps" => ["jason"], "plugins" => true, "srcs" => srcs} = out["formatter"]
  want = [".formatter.exs", "mix.exs", "*.heex", "*.ex", "config/**/*.ex", "config/**/*.exs",
          "lib/**/*.ex", "lib/**/*.exs", "src/file*.erl", "test/*_x.exs",
          "priv/*/migrations/.formatter.exs", "priv/*/migrations/**"]
  if srcs != want, do: raise("got #{inspect(srcs)}")'
printf 'defmodule Reads.MixProject do\n  use Mix.Project\n  def project, do: [app: :reads, version: File.read!("VERSION")]\nend\n' >"$project/mix.exs"
check "a mix.exs reading another file fails, naming it" fails_saying "VERSION" project_exs

# ── inspect ─────────────────────────────────────────────────────────────────
# What a fetched package's native half needs (the repository rule's script):
# what it publishes precompiled, and how it builds otherwise.
echo "inspect"
pkgs="$work/pkgs"
# package <name> <project keywords>: a Hex-like package with that mix.exs.
package() {
  mkdir -p "$pkgs/$1/lib" "$pkgs/$1/_rules_elixir"
  printf 'defmodule P.%s.MixProject do\n  use Mix.Project\n  @version "0.2.0"\n  def project, do: [app: :%s, version: @version, %s]\nend\n' \
    "$(printf '%s' "${1:0:1}" | tr '[:lower:]' '[:upper:]')${1:1}" "$1" "$2" >"$pkgs/$1/mix.exs"
}
inspect_pkg() { elixir "$driver/../hex/inspect.exs" "$pkgs/$1" "$pkgs/$1.json" mix "$1"; }
# native <package> <elixir assertions on `native`>: passes unless they raise.
native() { elixir -e "native = \"$pkgs/$1.json\" |> File.read!() |> JSON.decode!() |> Map.fetch!(\"native\"); $2"; }

package make_pre 'compilers: [:elixir_make] ++ Mix.compilers(), make_targets: ["all"],
    make_env: fn -> %{"DIR" => Missing.Dep.dir()} end,
    make_precompiler: {:nif, CCPrecompiler},
    make_precompiler_url: "https://example.com/v#{@version}/@{artefact_filename}"'
printf '%%{}\n' >"$pkgs/make_pre/checksum.exs"
check "cc_precompiler: reads its URL; a make_env calling its deps doesn't stop it" inspect_pkg make_pre
check "cc_precompiler: precompiled from make_precompiler_url, Makefile as the fallback" native make_pre '
  %{"precompiled" => [%{"kind" => "make", "checksum_file" => "checksum.exs",
                        "url" => "https://example.com/v0.2.0/@{artefact_filename}"}],
    "source" => %{"kind" => "make", "targets" => ["all"], "env_resolved" => false}} = native'

check "the toolchain OTP's NIF version, the most a precompiled NIF may be" \
  elixir -e "%{\"nif_version\" => v} = \"$pkgs/make_pre.json\" |> File.read!() |> JSON.decode!(); ^v = to_string(:erlang.system_info(:nif_version))"

package make_src 'compilers: [:elixir_make] ++ Mix.compilers(), make_cwd: "c_src", make_env: %{"A" => 1},
    make_targets: ["all"], make_args: ["-j1", "V=1"]'
inspect_pkg make_src >/dev/null 2>&1
check "elixir_make, nothing published: the Makefile, make_cwd, make_env, make_args after the targets" native make_src '
  %{"precompiled" => [], "source" => %{"kind" => "make", "makefile" => "Makefile", "cwd" => "c_src",
                                       "targets" => ["all", "-j1", "V=1"], "env" => %{"A" => "1"}, "env_resolved" => true}} = native'

# As elixir_make: make_force_build, or a -dev version, builds from source
# whatever is published.
package forced 'compilers: [:elixir_make] ++ Mix.compilers(), make_force_build: true,
    make_precompiler: {:nif, CCPrecompiler}, make_precompiler_url: "https://example.com/@{artefact_filename}"'
printf '%%{}\n' >"$pkgs/forced/checksum.exs"
inspect_pkg forced >/dev/null 2>&1
check "make_force_build: the Makefile, not what's published" native forced '
  %{"precompiled" => [], "source" => %{"kind" => "make"}} = native'
mkdir -p "$pkgs/dev_ver/lib"
printf 'defmodule DevVer.MixProject do\n  use Mix.Project\n  def project, do: [app: :dev_ver, version: "0.3.0-dev", compilers: [:elixir_make] ++ Mix.compilers(), make_precompiler: {:nif, CCPrecompiler}, make_precompiler_url: "https://example.com/@{artefact_filename}"]\nend\n' >"$pkgs/dev_ver/mix.exs"
printf '%%{}\n' >"$pkgs/dev_ver/checksum.exs"
inspect_pkg dev_ver >/dev/null 2>&1
check "a -dev version: the Makefile, not what's published" native dev_ver '
  %{"precompiled" => [], "source" => %{"kind" => "make"}} = native'

package rust_pre 'deps: []'
cat >"$pkgs/rust_pre/lib/impl.ex" <<'EX'
defmodule RustPre.Impl do
  version = Mix.Project.config()[:version]
  use RustlerPrecompiled, otp_app: :rust_pre, crate: "rust_pre", version: version,
    base_url: "https://example.com/rust_pre/releases/download/v#{version}"
end
EX
printf '%%{}\n' >"$pkgs/rust_pre/checksum-Elixir.RustPre.Impl.exs"
inspect_pkg rust_pre >/dev/null 2>&1
check "rustler_precompiled: base_url as a template on the version" native rust_pre '
  %{"precompiled" => [%{"kind" => "rustler", "checksum_files" => ["checksum-Elixir.RustPre.Impl.exs"],
                        "base_url" => "https://example.com/rust_pre/releases/download/v{version}"}],
    "source" => nil} = native'

package rust_link 'deps: []'
printf 'defmodule RustLink.Impl do\n  use RustlerPrecompiled, otp_app: :rust_link, crate: "x", base_url: url()\nend\n' >"$pkgs/rust_link/lib/impl.ex"
printf '%%{}\n' >"$pkgs/rust_link/checksum-Elixir.RustLink.Impl.exs"
# Hex sorts links by name, so a Changelog's github.com URL comes first.
printf '{<<"links">>,[{<<"Changelog">>,<<"https://github.com/o/rust_link/blob/main/CHANGELOG.md">>},{<<"GitHub">>,<<"https://github.com/o/rust_link/">>}]}.\n' >"$pkgs/rust_link/_rules_elixir/metadata.config"
inspect_pkg rust_link >/dev/null 2>&1
check "rustler_precompiled: a computed base_url falls back to the GitHub link's releases" native rust_link '
  %{"precompiled" => [%{"base_url" => "https://github.com/o/rust_link/releases/download/v{version}"}]} = native'

package rust_src 'deps: []'
printf 'defmodule RustSrc.Native do\n  use Rustler, otp_app: :rust_src, crate: "rust_src"\nend\n' >"$pkgs/rust_src/lib/native.ex"
mkdir -p "$pkgs/rust_src/native/rust_src" && printf '[package]\nname = "rust_src"\n' >"$pkgs/rust_src/native/rust_src/Cargo.toml"
inspect_pkg rust_src >/dev/null 2>&1
check "rustler without precompiled artifacts: cargo, which fails at fetch time" native rust_src '
  %{"precompiled" => [], "source" => %{"kind" => "cargo"}} = native'

# rustler_precompiled itself: `use Rustler` in a quote, for forced builds, and
# no crate of its own.
package rustler_lib 'deps: []'
printf 'defmodule RustlerLib do\n  defmacro __using__(opts) do\n    quote do\n      use Rustler, unquote(opts)\n    end\n  end\nend\n' >"$pkgs/rustler_lib/lib/rustler_lib.ex"
inspect_pkg rustler_lib >/dev/null 2>&1
check "a library mentioning use Rustler, with no crate, builds nothing" native rustler_lib 'nil = native'

package plain 'deps: []'
inspect_pkg plain >/dev/null 2>&1
check "no native code: nothing" native plain 'nil = native'

# rebar3: each way a package builds outside rebar3's compile, which fails at
# fetch time rather than shipping without its NIF.
rebar_pkg() { # rebar_pkg <name> <rebar.config terms>
  mkdir -p "$pkgs/$1/src" "$pkgs/$1/_rules_elixir"
  printf '{application, %s, [{vsn, "1.0.0"}]}.\n' "$1" >"$pkgs/$1/src/$1.app.src"
  printf '%s\n' "$2" >"$pkgs/$1/rebar.config"
  elixir "$driver/../hex/inspect.exs" "$pkgs/$1" "$pkgs/$1.json" rebar3 "$1" >/dev/null 2>&1
}
rebar_pkg r_hook2 '{pre_hooks, [{compile, "make -C c_src"}]}.'
rebar_pkg r_hook3 '{pre_hooks, [{"(linux|darwin)", compile, "make -C c_src"}]}.'
rebar_pkg r_post '{post_hooks, [{app_compile, "make"}]}.'
rebar_pkg r_pc '{plugins, [pc]}.
{provider_hooks, [{post, [{compile, {pc, compile}}]}]}.'
rebar_pkg r_plain '{erl_opts, [debug_info]}.
{pre_hooks, [{eunit, "echo not a build"}]}.'
for p in r_hook2 r_hook3 r_post r_pc; do
  check "rebar3 $(sed -n 1p "$pkgs/$p/rebar.config"): rebar3, which fails at fetch time" \
    native "$p" '%{"source" => %{"kind" => "rebar3"}} = native'
done
check "rebar3 with no compile hook: nothing" native r_plain 'nil = native'

# ── test ────────────────────────────────────────────────────────────────────
echo "test"
cov="$work/cov"
mkdir -p "$cov"
printf 'apps/demo/lib/demo.ex\napps/demo/src/demo_erl.erl\n' >"$cov/manifest"
check "suite passes with a tag excluded (--exclude slow)" drive "$s1" test test.json --exclude slow
check "a failing test fails the suite" fails drive "$s1" test test.json
check "a test file that doesn't compile fails the suite" \
  fails drive "$s1" test test_broken.json --exclude slow
# Logger runs from boot, so config :logger applies only if it starts again:
# mix app.start stops it before starting the app, unless --no-start.
check "starting the app applies config :logger (level, default handler, formatter)" \
  drive "$s1" test test_logger.json
check "no_start leaves Logger as the VM booted it, as mix test --no-start does" \
  drive "$s1" test test_logger_no_start.json
# What `bazel coverage` sets for the test.
with_coverage() { (export COVERAGE=1 COVERAGE_DIR="$cov" COVERAGE_MANIFEST="$cov/manifest" && "$@"); }
lcov="$cov/elixir_coverage.dat"
check "coverage run passes" with_coverage drive "$s1" test test.json --exclude slow
check "LCOV covers the Elixir and Erlang modules" test "$(grep -c end_of_record "$lcov")" = 2
check "LCOV maps Erlang lines to the source" grep -qx "SF:apps/demo/src/demo_erl.erl" "$lcov"
# lib/demo.ex:17 is Demo.Ignored.hi/0, which the suite calls.
check "LCOV honours test_coverage ignore_modules" \
  eval "grep -qx 'DA:9,1' '$lcov' && ! grep -qx 'DA:17,.*' '$lcov'"
# The baseline `bazel coverage` merges in for each app: the same lines, at 0.
baseline="$s1/baseline.dat"
lines() { grep -E '^(SF|DA):' "$1" | sed 's/,[0-9]*$//'; }
check "baseline coverage writes" drive "$s1" baseline baseline.json
check "baseline has every line at 0 calls" \
  eval "grep -q '^DA:' '$baseline' && ! grep -qE '^DA:[0-9]+,[1-9]' '$baseline' && ! grep -qE '^LH:[1-9]' '$baseline'"
check "baseline lists exactly the lines the test run reports" diff <(lines "$baseline") <(lines "$lcov")

# ── run ─────────────────────────────────────────────────────────────────────
echo "run"
check "expression passes with the app loaded" drive "$s1" run run_ok.json
check "Mix.raise fails it" fails drive "$s1" run run_bad.json
check "runtime.exs deep-merges into config, as Mix does" drive "$s1" run run_merge.json
check "start = True applies config :logger, as mix run does" drive "$s1" run run_logger.json
check "start = False leaves Logger as booted, as mix run --no-start does" \
  drive "$s1" run run_logger_no_start.json

# ── format ──────────────────────────────────────────────────────────────────
echo "format"
check "formatted project passes" drive "$s1" format format.json
printf 'defmodule Ugly do\ndef x,do: 1\nend\n' >"$s2/apps/demo/lib/ugly.ex"
check "an unformatted file fails, naming it" fails_saying "lib/ugly.ex" drive "$s2" format format.json
# Mix loads config before any task, and formatter plugins read it (Spark's
# section order). Here .formatter.exs itself reads it: 0 inputs unless loaded.
s3="$(sandbox 3)"
printf '[inputs: if(Application.get_env(:demo, :flag) == :on, do: ["lib/**/*.ex"], else: [])]\n' \
  >"$s3/apps/demo/.formatter.exs"
printf '{"project_dir": "apps/demo", "mix_exs": "apps/demo/mix.exs", "code_paths": [], "deps_paths": {},
  "config": {"entry": "apps/demo/config/config.exs", "env": "dev"}}' >"$s3/format_config.json"
check "loads the project's config first, as mix format does" \
  says "1 file(s) formatted" drive "$s3" format format_config.json
rm "$s3/apps/demo/.formatter.exs"
check "a .formatter.exs missing from srcs fails, saying how to add it" \
  fails_saying '".formatter.exs" in srcs' drive "$s3" format format_config.json
# Spark.Formatter calls each DSL its config names. One the test can't load
# fails here, named, instead of Spark running `mix compile` (a Hex prompt).
printf 'defmodule Spark.Formatter do\nend\n' >"$work/spark_formatter.ex"
mkdir -p "$s3/spark/ebin"
elixirc -o "$s3/spark/ebin" "$work/spark_formatter.ex" >/dev/null
printf 'import Config\nconfig :spark, formatter: [remove_parens?: true, "Missing.Dsl": []]\n' \
  >"$s3/apps/demo/config/spark.exs"
printf '[inputs: []]\n' >"$s3/apps/demo/.formatter.exs"
printf '{"project_dir": "apps/demo", "mix_exs": "apps/demo/mix.exs", "code_paths": ["spark/ebin"], "deps_paths": {},
  "config": {"entry": "apps/demo/config/spark.exs", "env": "dev"}}' >"$s3/format_spark.json"
check "a Spark DSL the test can't load fails, naming it" \
  fails_saying "Missing.Dsl, which this test can't load" drive "$s3" format format_spark.json
# mix_project names the fix target, which needs no mix deps.get.
printf '{"project_dir": "apps/demo", "mix_exs": "apps/demo/mix.exs", "code_paths": [], "deps_paths": {},
  "fix_target": "//apps/demo:format_fix"}' >"$s2/format_named.json"
check "a failure names the fix target to bazel run" \
  fails_saying "bazel run //apps/demo:format_fix" drive "$s2" format format_named.json

# ── format_fix ──────────────────────────────────────────────────────────────
# `bazel run` runs elixir_format_fix from its runfiles (the sandbox here) and
# names the workspace, whose files the runfiles' are (copies here, so a write
# through the runfiles shows).
echo "format_fix"
s4="$(sandbox 4)"
ws="$work/workspace"
mkdir -p "$ws/apps"
cp -R "$s4/apps/demo" "$ws/apps/demo"
for root in "$s4" "$ws"; do printf 'defmodule Ugly do\ndef x,do: 1\nend\n' >"$root/apps/demo/lib/ugly.ex"; done
# Everything old: what the fix writes is then newer than the reference.
find "$ws" -type f -exec touch -t 200001010000 {} +
touch -t 200001010000 "$work/fix_ref"
fix() { # fix [<spec>]: as `bazel run //apps/demo:format_fix` runs it; output in fix.log too
  (export BUILD_WORKSPACE_DIRECTORY="$ws" && drive "$s4" format_fix "${1:-format.json}") 2>&1 | tee "$work/fix.log"
}
check "formats an unformatted file and exits 0" fix
check "prints the file it changed, from the workspace root" grep -qx "apps/demo/lib/ugly.ex" "$work/fix.log"
check "the file is as mix format writes it" \
  diff <(printf 'defmodule Ugly do\n  def x, do: 1\nend\n') "$ws/apps/demo/lib/ugly.ex"
check "formatted files are untouched (only ugly.ex is written)" \
  test "$(cd "$ws" && find . -type f -newer "$work/fix_ref")" = "./apps/demo/lib/ugly.ex"
check "writes the workspace's file, not the runfiles'" grep -qx "def x,do: 1" "$s4/apps/demo/lib/ugly.ex"
cp "$ws/apps/demo/lib/ugly.ex" "$s4/apps/demo/lib/ugly.ex" # as the next build's runfiles have it
check "the format test passes on the result" drive "$s4" format format.json
check "run again, it changes nothing and exits 0" says "already formatted" fix
check "it prints no file then" fails grep -q "\.ex$" "$work/fix.log"
no_workspace() { (unset BUILD_WORKSPACE_DIRECTORY && drive "$s4" format_fix format.json); }
check "outside bazel run (no BUILD_WORKSPACE_DIRECTORY) it fails, saying so" \
  fails_saying 'run it with `bazel run`' no_workspace
printf '{"project_dir": "../other_repo/demo", "mix_exs": null, "code_paths": [], "deps_paths": {}}' >"$s4/format_external.json"
check "a project in another repository fails: it isn't the workspace's" \
  fails_saying "external repository" fix format_external.json
# As mix format: a file that fails to format is named and fails the run, and
# the others are written anyway.
for root in "$s4" "$ws"; do
  printf 'defmodule Broken do\n' >"$root/apps/demo/lib/broken.ex"
  printf 'defmodule Ugly2 do\ndef y,do: 2\nend\n' >"$root/apps/demo/lib/ugly2.ex"
done
check "a file that doesn't parse fails the run, naming it" fails_saying "failed for file: apps/demo/lib/broken.ex" fix
check "the other files are formatted anyway" grep -qx "  def y, do: 2" "$ws/apps/demo/lib/ugly2.ex"

# ── lock ────────────────────────────────────────────────────────────────────
echo "lock"
check "every lock entry reached (test-only, git and transitive deps)" drive "$s1" lock lock.json
{
  grep -vx '}' "$s1/apps/demo/mix.lock"
  printf '  "telemetry": {:hex, :telemetry, "1.3.0", "", [:rebar3], [], "hexpm", ""},\n}\n'
} >"$s2/apps/demo/mix.lock"
check "an orphaned entry fails, naming it" fails_saying "telemetry" drive "$s2" lock lock.json

# ── iex ─────────────────────────────────────────────────────────────────────
echo "iex"
ex_lib="$(elixir -e 'IO.write(Path.dirname(to_string(:code.lib_dir(:elixir))))')"
limit() { if command -v timeout >/dev/null; then timeout 60 "$@"; else "$@"; fi; } # macOS has no timeout
iex_shell() { # iex_shell <spec> <expression typed at the prompt>
  printf '%s\n' "$2" | (cd "$s1" && limit erl -noshell \
    -elixir_root "$ex_lib" -pa "$ex_lib/elixir/ebin" -pa "$ex_lib/iex/ebin" \
    -pa "$ex_lib/mix/ebin" -pa "$ex_lib/logger/ebin" -pa "$work/driver_ebin" \
    -user elixir -extra --no-halt +iex -e "RulesElixir.Shell.setup(\"$1\")")
}
check "shell opens on the built app, compile_env applied" \
  says "{:shell_sees, :on}" iex_shell iex.json '{:shell_sees, Demo.flag()}'
check "a shell that starts the app has config :logger applied, as iex -S mix does" \
  says "{:shell_level, :warning}" iex_shell iex_logger.json '{:shell_level, Logger.level()}'

echo
if [ "$failures" -eq 0 ]; then
  echo "all driver checks passed"
else
  echo "$failures driver check(s) failed"
  exit 1
fi
