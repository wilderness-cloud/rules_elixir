#!/usr/bin/env bash
# Run by CI after `bazel test //...`: `bazel coverage` gives one LCOV report
# covering Elixir and Erlang sources, as a coverage service would read it.
set -euo pipefail
cd "$(dirname "$0")"

# The combined LCOV report is Bazel's default since 9.0.
bazel coverage --config=ci //simple:test //erlang:test
report="$(bazel info --config=ci output_path)/_coverage/_coverage_report.dat"
[[ -s "$report" ]] || { echo "FAIL: no combined report at $report" >&2; exit 1; }

for src in simple/lib/greeter.ex erlang/src/calc.erl; do
  # The source's record: SF:<path>, then DA:<line>,<hits> lines, then LH (hit).
  hit="$(awk -v sf="SF:$src" '$0 == sf {on = 1} on && /^LH:/ {print substr($0, 4); exit}' "$report")"
  [[ -n "$hit" && "$hit" -gt 0 ]] || {
    grep '^SF:' "$report" >&2 || true
    echo "FAIL: $src is missing from the report, or no line of it ran" >&2
    exit 1
  }
  echo "ok    $src: $hit lines hit"
done
