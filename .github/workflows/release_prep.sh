#!/usr/bin/env bash
# Builds a release's source archive and prints its release notes.
#
# bazel-contrib's reusable release workflow (release.yaml) calls this with the
# tag being released, e.g. v0.1.0, from a checkout of that tag. It uploads
# rules_elixir-<tag>.tar.gz and puts what this prints on stdout above the
# notes GitHub generates. ci.yml's `release` job runs it on every change,
# under a tag that stays on the runner.
set -o errexit -o nounset -o pipefail

TAG=$1
VERSION="${TAG#v}"

# The prefix GitHub gives its own source archives, so that switching between
# a release archive and one of GitHub's keeps the same strip_prefix
# (.bcr/source.template.json).
PREFIX="rules_elixir-${VERSION}"
ARCHIVE="rules_elixir-${TAG}.tar.gz"

# .gitattributes says what the archive leaves out. gzip -n stores no name or
# timestamp, so the same tag gives the same bytes.
git archive --format=tar --prefix="${PREFIX}/" "${TAG}" | gzip -n >"${ARCHIVE}"

cat <<EOF
## Using this release

Add to your \`MODULE.bazel\`:

\`\`\`starlark
bazel_dep(name = "wilderness_rules_elixir", version = "${VERSION}")
\`\`\`

For shorter labels (\`@rules_elixir//elixir:defs.bzl\`), name the repository:

\`\`\`starlark
bazel_dep(name = "wilderness_rules_elixir", version = "${VERSION}", repo_name = "rules_elixir")
\`\`\`

Then follow the [quick start](https://github.com/wilderness-cloud/rules_elixir/blob/${TAG}/README.md#quick-start).
EOF
