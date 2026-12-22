#!/usr/bin/env bash
# Run by CI after `bazel test //...`:
#
#   1. `bazel coverage` gives one LCOV report covering Elixir and Erlang
#      sources, as a coverage service would read it. An app no test touches
#      is in it too, at 0%, from its baseline.
#   2. on Linux, the NIFs nifs/ builds from source (argon2_elixir and exqlite,
#      their own Makefiles under zig) cross-build for linux_arm64.
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" == "Linux" ]]; then
  arm=(--config=ci --platforms=@rules_elixir//elixir/platforms:linux_arm64_platform)
  bazel build "${arm[@]}" @nifs_deps//:argon2_elixir @nifs_deps//:exqlite
  for app in argon2_elixir exqlite; do
    dir="$(bazel cquery "${arm[@]}" --output=files "@nifs_deps//:$app" 2>/dev/null)"
    nifs="$(find -L "$dir" -path '*/priv/*.so')"
    [[ -n "$nifs" ]] || { find "$dir" >&2; echo "FAIL: $app has no NIF in priv/" >&2; exit 1; }
    for f in $nifs; do
      file -L "$f" | grep -q 'ARM aarch64' || { file -L "$f" >&2; echo "FAIL: $f is not arm64" >&2; exit 1; }
    done
    echo "ok    $app: its Makefile's NIF cross-built for arm64 ($(basename $nifs))"
  done
fi

# The combined LCOV report is Bazel's default since 9.0. //release:clock has
# no ExUnit suite; built alongside the tests, its baseline (every line it
# could run, at 0) joins the report. The filter has to name it: by default
# Bazel instruments only the tests' packages.
bazel coverage --config=ci --instrumentation_filter='^//' //simple:test //erlang:test //release:clock
report="$(bazel info --config=ci output_path)/_coverage/_coverage_report.dat"
[[ -s "$report" ]] || { echo "FAIL: no combined report at $report" >&2; exit 1; }

# record <src> <LF|LH>: a count from the source's record (SF:<path>, its
# DA:<line>,<hits> lines, then LF found and LH hit).
record() { awk -v sf="SF:$1" -v key="$2:" '$0 == sf {on = 1} on && index($0, key) == 1 {print substr($0, 4); exit}' "$report"; }
missing() {
  grep '^SF:' "$report" >&2 || true
  echo "FAIL: $1" >&2
  exit 1
}

for src in simple/lib/greeter.ex erlang/src/calc.erl; do
  hit="$(record "$src" LH)"
  [[ -n "$hit" && "$hit" -gt 0 ]] || missing "$src is missing from the report, or no line of it ran"
  echo "ok    $src: $hit lines hit"
done

found="$(record release/lib/clock.ex LF)"
hit="$(record release/lib/clock.ex LH)"
[[ -n "$found" && "$found" -gt 0 && "$hit" == 0 ]] ||
  missing "release/lib/clock.ex should be in the report with its lines at 0 (LF=$found LH=$hit)"
echo "ok    release/lib/clock.ex: untested, $found lines at 0"
