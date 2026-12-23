#!/usr/bin/env bash
# Builds a release's source archive and prints its release notes.
#
# bazel-contrib's reusable release workflow (release.yaml) calls this with the
# tag being released, v0.1.0 or a release candidate's v0.2.0-rc.1, from a
# checkout of that tag. It uploads rules_elixir-<tag>.tar.gz and puts what
# this prints on stdout above the notes GitHub generates. ci.yml's `release`
# job runs it on every change, under tags that stay on the runner.
set -o errexit -o nounset -o pipefail

TAG=$1
"$(dirname "$0")/check_tag.sh" "$TAG"
VERSION="${TAG#v}"

# The prefix GitHub gives its own source archives, so that switching between
# a release archive and one of GitHub's keeps the same strip_prefix
# (.bcr/source.template.json).
PREFIX="rules_elixir-${VERSION}"
ARCHIVE="rules_elixir-${TAG}.tar.gz"

# .gitattributes says what the archive leaves out. gzip -n stores no name or
# timestamp, so the same tag gives the same bytes.
git archive --format=tar --prefix="${PREFIX}/" "${TAG}" | gzip -n >"${ARCHIVE}"
INTEGRITY="sha256-$(openssl dgst -sha256 -binary "${ARCHIVE}" | openssl base64 -A)"
URL="https://github.com/wilderness-cloud/rules_elixir/releases/download/${TAG}/${ARCHIVE}"

if [[ "$VERSION" == *-rc.* ]]; then
  FINAL="${VERSION%%-rc.*}"
  cat <<EOF
## Release candidate

This is a release candidate for ${FINAL}, to try before ${FINAL} is released.
Bazel ranks it below ${FINAL}, and a build gets it only when a \`bazel_dep\`
names this version. Please report problems with it as issues.

EOF
fi

cat <<EOF
## Using this release

If this version is on the
[Bazel Central Registry](https://registry.bazel.build/modules/wilderness_rules_elixir),
add to your \`MODULE.bazel\`:

\`\`\`starlark
bazel_dep(name = "wilderness_rules_elixir", version = "${VERSION}")
\`\`\`

Otherwise, take it straight from this release:

\`\`\`starlark
bazel_dep(name = "wilderness_rules_elixir")
archive_override(
    module_name = "wilderness_rules_elixir",
    urls = ["${URL}"],
    strip_prefix = "${PREFIX}",
    integrity = "${INTEGRITY}",
)
\`\`\`

For shorter labels (\`@rules_elixir//elixir:defs.bzl\`), name the repository
with \`repo_name = "rules_elixir"\` on the \`bazel_dep\`.

Then follow the [quick start](https://github.com/wilderness-cloud/rules_elixir/blob/${TAG}/README.md#quick-start).
EOF
