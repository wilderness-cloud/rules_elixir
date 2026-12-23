#!/usr/bin/env bash
# Run by CI after `bazel test //...`:
#
#   1. `bazel coverage` gives one LCOV report covering Elixir and Erlang
#      sources, as a coverage service would read it. An app no test touches
#      is in it too, at 0%, from its baseline.
#   2. on Linux, the NIFs nifs/ builds from source (argon2_elixir and exqlite,
#      their own Makefiles under zig) cross-build for linux_arm64.
#   3. a build fetches the precompiled NIFs of the platform it targets and no
#      other's: lazy_html's and ex_secp256k1's for linux_arm64, which then
#      compile in without the network.
#   4. on macOS, the actions running the Makefiles of 2. use Xcode's clang
#      (apple_support's toolchain) and carry its Xcode environment and Mac
#      requirement. `bazel test` has already loaded the NIFs they built.
set -euo pipefail
cd "$(dirname "$0")"

# Each package's precompiled NIF for each platform is a repository of its
# own, which only that platform's branch of the package's select() names. In
# an output base of its own, so that nothing an earlier build fetched counts;
# with no disk cache and no network, so that the compiles run and have to find
# the artifacts where the repositories put them (rustler_precompiled would
# download its own otherwise).
base="$(mktemp -d "${TMPDIR:-/tmp}/rules_elixir_nifs.XXXXXX")"
fresh=(--output_base="$base")
cleanup() {
  bazel "${fresh[@]}" shutdown >/dev/null 2>&1 || true
  chmod -R u+w "$base" 2>/dev/null || true
  rm -rf "$base"
}
trap cleanup EXIT
one=(--config=ci --platforms=@rules_elixir//elixir/platforms:linux_arm64_platform
  --experimental_convenience_symlinks=ignore --disk_cache= --sandbox_default_allow_network=false)
bazel "${fresh[@]}" build "${one[@]}" @nifs_deps//:lazy_html @nifs_deps//:ex_secp256k1

# external/ holds the repositories this output base fetched, by canonical name
# (…+<hub>__<app>__nif_<platform>), each with a .marker file beside it.
fetched="$(ls "$base/external" | sed -nE 's/^.*[+~]([^+~]+__nif_[a-z0-9_]+)$/\1/p' | sort | xargs)"
want="nifs_deps__ex_secp256k1__nif_linux_arm64 nifs_deps__lazy_html__nif_linux_arm64"
if [[ "$fetched" != "$want" ]]; then
  ls "$base/external" >&2
  echo "FAIL: a linux_arm64 build fetched the NIF repositories '$fetched', not '$want'" >&2
  exit 1
fi
for pkg in "$base"/external/*+nifs_deps__lazy_html "$base"/external/*+nifs_deps__ex_secp256k1; do
  if [[ -e "$pkg/_precompiled" || -e "$pkg/_rustler_precompiled" ]]; then
    echo "FAIL: $pkg downloaded NIFs itself" >&2
    exit 1
  fi
done
echo "ok    a linux_arm64 build fetched linux_arm64's precompiled NIFs and no other platform's"

execroot="$(bazel "${fresh[@]}" info "${one[@]}" execution_root 2>/dev/null)"
for app in lazy_html ex_secp256k1; do
  dir="$(bazel "${fresh[@]}" cquery "${one[@]}" --output=files "@nifs_deps//:$app" 2>/dev/null)"
  nifs="$(find -L "$execroot/$dir" -path '*/priv/*.so')"
  [[ -n "$nifs" ]] || { find -L "$execroot/$dir" >&2; echo "FAIL: $app has no NIF in priv/" >&2; exit 1; }
  for f in $nifs; do
    file -L "$f" | grep -q 'ARM aarch64' || { file -L "$f" >&2; echo "FAIL: $f is not arm64" >&2; exit 1; }
  done
  echo "ok    $app: its precompiled NIF for linux_arm64 (${nifs##*/}), compiled in offline"
done
bazel "${fresh[@]}" shutdown >/dev/null 2>&1 || true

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

if [[ "$(uname -s)" == "Darwin" ]]; then
  log="$base/aquery.log" # cleanup removes $base
  for app in argon2_elixir exqlite; do
    if ! action="$(bazel aquery --config=ci "mnemonic('ElixirNifMake', deps(@nifs_deps//:$app))" 2>"$log")"; then
      cat "$log" >&2
      echo "FAIL: aquery for $app's Makefile action failed" >&2
      exit 1
    fi
    for want in wrapped_clang XCODE_VERSION_OVERRIDE APPLE_SDK_PLATFORM requires-darwin; do
      grep -qF "$want" <<<"$action" || { echo "$action" >&2; echo "FAIL: $app's Makefile action has no $want" >&2; exit 1; }
    done
    echo "ok    $app: its Makefile runs with Xcode's clang, in Xcode's environment"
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
