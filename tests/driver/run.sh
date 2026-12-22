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
#               Mix env under the parent's config
#   strict_deps BUILD deps that disagree with mix.exs fail, with the fix
#   project     the deps mix.exs declares, per env, as the hub's mix.bzl gets
#               them (the repository rule's script, not the driver)
#   test        ExUnit passes and fails as it should; tag filters; a broken
#               test file fails; LCOV coverage with ignore_modules honoured
#   run         elixir_run_test passes, and fails on Mix.raise
#   format      elixir_format_test passes, catches an unformatted file, and
#               loads the project's config first
#   lock        mix_lock_test passes, and catches an orphaned lock entry
#   iex         elixir_iex opens a shell on the built app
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
  compile_spec() { # compile_spec <deps_apps> <build_deps_apps> [<erlc_opts_etf>]
    printf '{%s, "version": "0.1.0", "language": "elixir", "out": "%s", "code_paths": [],
      "elixir_srcs": ["apps/demo/lib/demo.ex"], "erlang_srcs": ["apps/demo/src/demo_erl.erl"],
      "leex_srcs": ["apps/demo/src/demo_lexer.xrl"], "yecc_srcs": ["apps/demo/src/demo_parser.yrl"], "include_dirs": [], "app_src": null, "mix_env": "prod",
      "erlc_opts_etf": "%s", "elixirc_opts_etf": "", "app_spec_etf": "", "mod": "",
      "extra_applications": ["logger"], "included_applications": [], "deps_apps": %s,
      "build_deps_apps": %s, "strict_deps": true, "optional_deps_apps": [], "priv": [],
      "include_files": [], "config": {"entry": "apps/demo/config/config.exs", "env": "prod"},
      "warnings_as_errors": true, "mix_compilers": []}' "$common" "$out" "${3:-}" "$1" "$2"
  }
  compile_spec '["jason"]' '["esbuild"]' >"$root/compile.json"
  compile_spec '["esbuild"]' '[]' >"$root/compile_drift.json"
  # erlc_options: [] (Mix's default; "g2o=" is []'s ETF).
  compile_spec '["jason"]' '["esbuild"]' 'g2o=' >"$root/compile_erlc_opts.json"

  # A Hex package under a project built for test, as beam_app's spec has it
  # with dep_env = "prod".
  mkdir -p "$root/deps"
  cp -R "$here/env_dep" "$root/deps/env_dep"
  printf '{"app": "env_dep", "version": "0.1.0", "language": "elixir", "project_dir": "deps/env_dep",
    "out": "%s", "code_paths": [], "elixir_srcs": ["deps/env_dep/lib/env_dep.ex"], "erlang_srcs": [],
    "leex_srcs": [], "yecc_srcs": [], "include_dirs": [], "app_src": null, "mix_exs": null,
    "mix_env": "prod", "parent_env": "test", "erlc_opts_etf": "", "elixirc_opts_etf": "",
    "app_spec_etf": "", "mod": "", "extra_applications": [], "included_applications": [],
    "deps_apps": [], "build_deps_apps": [], "strict_deps": false, "optional_deps_apps": [],
    "priv": [], "include_files": [], "config": {"entry": "deps/env_dep/config/config.exs", "env": "test"},
    "warnings_as_errors": true, "mix_compilers": [], "env_vars": {}}' "$dep_out" >"$root/env_dep.json"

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
# Mix adds :debug_info to the project's erlc_options, [] by default.
s3="$(sandbox 3)"
check "compiles with erlc_options: []" drive "$s3" compile compile_erlc_opts.json
check "Erlang modules keep debug info under erlc_options: [], as Mix's do" \
  elixir -e "{:ok, {_, [debug_info: {:debug_info_v1, _, {code, _}}]}} = :beam_lib.chunks(~c\"$s3/$out/ebin/demo_erl.beam\", [:debug_info]); true = is_list(code)"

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

# ── test ────────────────────────────────────────────────────────────────────
echo "test"
cov="$work/cov"
mkdir -p "$cov"
printf 'apps/demo/lib/demo.ex\napps/demo/src/demo_erl.erl\n' >"$cov/manifest"
check "suite passes with a tag excluded (--exclude slow)" drive "$s1" test test.json --exclude slow
check "a failing test fails the suite" fails drive "$s1" test test.json
check "a test file that doesn't compile fails the suite" \
  fails drive "$s1" test test_broken.json --exclude slow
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
iex_shell() {
  printf '{:shell_sees, Demo.flag()}\n' | (cd "$s1" && limit erl -noshell \
    -elixir_root "$ex_lib" -pa "$ex_lib/elixir/ebin" -pa "$ex_lib/iex/ebin" \
    -pa "$ex_lib/mix/ebin" -pa "$ex_lib/logger/ebin" -pa "$work/driver_ebin" \
    -user elixir -extra --no-halt +iex -e 'RulesElixir.Shell.setup("iex.json")')
}
check "shell opens on the built app, compile_env applied" says "{:shell_sees, :on}" iex_shell

echo
if [ "$failures" -eq 0 ]; then
  echo "all driver checks passed"
else
  echo "$failures driver check(s) failed"
  exit 1
fi
