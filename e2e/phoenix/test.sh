#!/usr/bin/env bash
# Run by CI after `bazel test //...`: the release does what a deployment needs.
#
#   1. boots (bin/shop start), serves the home page over HTTP, and serves the
#      digested JS and CSS bundles that page links to
#   2. on Linux, builds for linux_arm64 from this host: ERTS and the NIFs are
#      arm64 (exqlite's precompiled NIF for the target, not the host)
#
# And first, from analysis alone: the rules_elixir driver compiles once for
# the whole workspace, though its apps build for prod (release), test (tests,
# format) and dev (iex). Under the test build, Hex packages compile in :prod,
# as Mix compiles dependencies, and the project's own app in test. And
# mix_project's format and lock tests are small.
set -euo pipefail
cd "$(dirname "$0")"

# BUILD.bazel sets the suite's size (medium), not format's or lock's.
small="$(bazel query --config=ci 'attr(size, "^small$", //:format + //:lock + //:test)' 2>/dev/null | sort)"
if [[ "$small" != $'//:format\n//:lock' ]]; then
  echo "$small" >&2
  echo "FAIL: the small tests are not exactly //:format and //:lock" >&2
  exit 1
fi
echo "ok    format and lock are small by default"

# //:iex is tagged manual, so named: it is the dev build.
aquery="$(bazel aquery --config=ci 'mnemonic("ElixirDriver", deps(//... + //:iex))' 2>/dev/null)"
drivers="$(grep -c 'Mnemonic: ElixirDriver' <<<"$aquery" || true)"
if [[ "$drivers" != 1 ]]; then
  grep -E 'Target:|Configuration:' <<<"$aquery" >&2 || true
  echo "FAIL: the driver compiles $drivers times, not once" >&2
  exit 1
fi
echo "ok    one driver compile for every configuration"

# Each compile's spec, as "<app> <Mix.env()> <the project's env>".
specs="$(bazel aquery --config=ci --include_file_write_contents --output=jsonproto \
  'mnemonic("ElixirSpec", deps(//:test))' 2>/dev/null |
  jq -r '.actions[].fileContents // empty | fromjson? | select(has("elixir_srcs")) | "\(.app) \(.mix_env) \(.parent_env)"' |
  sort -u)"
for want in "jason prod test" "shop test test"; do
  grep -qxF "$want" <<<"$specs" || {
    echo "$specs" >&2
    echo "FAIL: no compile with <app> <mix_env> <parent_env> = $want" >&2
    exit 1
  }
done
echo "ok    under test, Hex packages compile in prod and the project's app in test"

bazel build --config=ci //:release
release="$(bazel cquery --config=ci --output=files //:release 2>/dev/null)"

work="$(mktemp -d)"
pid=""
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

port=4123
DATABASE_PATH="$work/shop.db" \
  SECRET_KEY_BASE="$(head -c 48 /dev/urandom | base64 | tr -d '\n')" \
  PHX_SERVER=true PHX_HOST=localhost PORT="$port" \
  RELEASE_DISTRIBUTION=none RELEASE_TMP="$work" \
  "$release/bin/shop" start >"$work/shop.log" 2>&1 &
pid=$!

for _ in $(seq 1 60); do
  if curl -fsS "http://localhost:$port/" -o "$work/home.html" 2>/dev/null; then break; fi
  if ! kill -0 "$pid" 2>/dev/null; then cat "$work/shop.log" >&2; echo "FAIL: release exited" >&2; exit 1; fi
  sleep 1
done
[[ -s "$work/home.html" ]] || { cat "$work/shop.log" >&2; echo "FAIL: no response on :$port" >&2; exit 1; }
grep -q 'Phoenix Framework' "$work/home.html" || { echo "FAIL: not the home page" >&2; exit 1; }

# The digested bundles the layout links to (cache_manifest.json at work).
for kind in css js; do
  path="$(grep -oE "/assets/$kind/app-[0-9a-f]{32}\.$kind" "$work/home.html" | head -1)"
  [[ -n "$path" ]] || { echo "FAIL: home page links no digested $kind bundle" >&2; exit 1; }
  curl -fsS "http://localhost:$port$path" -o "$work/bundle.$kind"
  [[ -s "$work/bundle.$kind" ]] || { echo "FAIL: $path is empty" >&2; exit 1; }
  echo "ok    $path ($(wc -c <"$work/bundle.$kind") bytes)"
done
# daisyUI (a git dep, through NODE_PATH) made it into the CSS.
grep -q -- '--color-base-100' "$work/bundle.css" || { echo "FAIL: daisyUI is missing from the CSS" >&2; exit 1; }
echo "ok    release boots and serves its assets"

if [[ "$(uname -s)" == "Linux" ]]; then
  bazel build --config=ci --platforms=@rules_elixir//elixir/platforms:linux_arm64_platform //:release
  arm="$(bazel cquery --config=ci --platforms=@rules_elixir//elixir/platforms:linux_arm64_platform --output=files //:release 2>/dev/null)"
  for f in "$arm"/erts-*/bin/beam.smp "$arm"/lib/exqlite-*/priv/sqlite3_nif.so; do
    file -L "$f" | grep -q 'ARM aarch64' || { file -L "$f" >&2; echo "FAIL: $f is not arm64" >&2; exit 1; }
  done
  echo "ok    linux_arm64 release: ERTS and NIFs are aarch64"
fi
