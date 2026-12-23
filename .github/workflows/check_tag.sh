#!/usr/bin/env bash
# check_tag.sh <tag>: succeeds only for a release tag, vX.Y.Z, or a release
# candidate's, vX.Y.Z-rc.N. release.yaml's gate job and release_prep.sh run
# it, and ci.yml's release job checks what it accepts.
set -o errexit -o nounset -o pipefail

if [[ ! "${1-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]]; then
  echo "not a release tag: '${1-}' (want vX.Y.Z, or vX.Y.Z-rc.N for a release candidate)" >&2
  exit 1
fi
