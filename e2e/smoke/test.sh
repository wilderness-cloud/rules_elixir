#!/usr/bin/env bash
# Run by CI after `bazel test //...`: what `bazel run` gives a user.
set -euo pipefail
cd "$(dirname "$0")"

out="$(HELLO_FROM=smoke bazel run --config=ci //:release -- eval 'IO.puts(Hello.greet("CI"))')"
echo "$out"
[[ "$out" == *'"greeting":"Hello, CI!"'* && "$out" == *'"from":"smoke"'* ]] || {
  echo "FAIL: unexpected output from the release" >&2
  exit 1
}
