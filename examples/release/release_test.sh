#!/usr/bin/env bash
# Boots the release through its own bin/clock, as a deployment would.
set -euo pipefail

release="${RELEASE:?}"
# The release dir is read-only here; bin/clock writes nothing else.
export RELEASE_TMP="${TEST_TMPDIR:?}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -x "$release/bin/clock" ]] || fail "no bin/clock in $release"
[[ -f "$release/releases/0.1.0/env.sh" ]] || fail "rel/env.sh.eex not rendered"
grep -q 'RELEASE_DISTRIBUTION=none' "$release/releases/0.1.0/env.sh" || fail "env.sh lost its content"
ls "$release"/erts-*/bin/beam.smp >/dev/null || fail "no ERTS in the release"

# eval runs config/runtime.exs (a config provider), then the expression.
out="$(CLOCK_ZONE=Europe/London "$release/bin/clock" eval '
  {:ok, _} = Application.ensure_all_started(:clock)
  %DateTime{} = Clock.started_at()
  IO.puts("zone=" <> Clock.zone())
')"
[[ "$out" == *"zone=Europe/London"* ]] || fail "unexpected output: $out"

# Only the runtime closure ships: no Mix, no ExUnit.
for app in mix ex_unit; do
  if compgen -G "$release/lib/$app-*" >/dev/null; then fail "$app is in the release"; fi
done

echo "PASS"
