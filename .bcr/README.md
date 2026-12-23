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
