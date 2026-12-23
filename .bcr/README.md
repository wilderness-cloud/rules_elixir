# Bazel Central Registry

Each release is published to the [Bazel Central Registry](https://registry.bazel.build)
as `wilderness_rules_elixir`. The registry already has a `rules_elixir`, a
different project.

`.github/workflows/publish.yaml` fills these templates in after a release and
opens the registry's pull request. See
[publish-to-bcr's templates](https://github.com/bazel-contrib/publish-to-bcr/blob/main/templates/README.md)
for what each file holds.

- `metadata.template.json`: the module's homepage, repository and
  maintainers. Maintainers are emailed when a publish fails.
- `source.template.json`: where the registry downloads the release archive
  that `.github/workflows/release_prep.sh` builds.
- `presubmit.yml`: what the registry's CI runs before accepting a version.

## Before the first release

A maintainer sets these up once:

1. The repository is public. The registry and its presubmit download the
   release archive without credentials.
2. A fork of `bazelbuild/bazel-central-registry` exists at
   `wilderness-cloud/bazel-central-registry` (`registry_fork` in
   `publish.yaml`).
3. A classic personal access token with the `repo` and `workflow` scopes, from
   an account that can push to that fork, is stored as the repository secret
   `BCR_PUBLISH_TOKEN`.
4. The account that opens the registry's pull request (the token's) has
   signed Google's Contributor License Agreement, which the registry requires
   of every pull request.
5. A registry maintainer reviews the first version of a new module by hand.
   Later versions can be approved by a maintainer listed in
   `metadata.template.json`, by marking the pull request ready for review.
