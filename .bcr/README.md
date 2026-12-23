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
5. Immutable releases are on (Settings > General > Releases, once the
   repository is public). A published release's files and tag can't then be
   changed. Drafts can, which is why a release stays a draft until its
   attestations are attached (below).
6. A registry maintainer reviews the first version of a new module by hand.
   Later versions can be approved by a maintainer listed in
   `metadata.template.json`, by marking the pull request ready for review.
7. Last, the repository variable `PUBLISH_TO_BCR` is set to `true` (Settings >
   Secrets and variables > Actions > Variables). Until then `release.yaml`
   skips the publish job and publishes the GitHub release straight away, so a
   release is GitHub-only, used with the `archive_override` its notes give.
   Such a release can never go to the registry: its attestations would have to
   be added to a release that is already published, which an immutable
   release refuses. 0.1.0 is one; the next release is the first on the
   registry.

## Attestations

The registry's presubmit checks each version's `attestations.json` with
`slsa-verifier verify-github-attestation --source-uri github.com/wilderness-cloud/rules_elixir`.
It lists three attestations, each a `.intoto.jsonl` file on the GitHub
release:

| File | Attests | Signed by (builder ID) |
| --- | --- | --- |
| `rules_elixir-<tag>.tar.gz.intoto.jsonl` | the release archive | `https://github.com/bazel-contrib/.github/.github/workflows/release_ruleset.yaml` |
| `source.json.intoto.jsonl` | the registry entry's `source.json` | `https://github.com/bazel-contrib/publish-to-bcr/.github/workflows/publish.yaml` |
| `MODULE.bazel.intoto.jsonl` | the registry entry's `MODULE.bazel` | `https://github.com/bazel-contrib/publish-to-bcr/.github/workflows/publish.yaml` |

Each must have been made on `refs/tags/<tag>`, the tag in the release URL, or
on a branch. The registry rejects one made by a `pull_request` event.

What keeps that true:

- **The release stays a draft until all three are attached.** release.yaml's
  `release` job opens the draft with the archive and its attestation. The
  `publish` job adds the other two. Only then does `finalize` publish the
  release. An immutable release can't take files once it's published.
- **The repository is public.** A private repository gets artifact
  attestations only with GitHub Enterprise Cloud, and those are signed through
  GitHub's own Sigstore instance. slsa-verifier checks the public Sigstore
  log.
- **`attest` stays on in `publish.yaml`.** Once a version in the registry has
  an `attestations.json`, the registry fails any later version without one.
- **A retry of `publish.yaml` by hand is dispatched from `main` or from the
  release's own tag**, never from a pull request's branch or another tag.

ci.yml's release dry run fails if `release.yaml` stops making a draft, if
`publish.yaml` turns `attest` off, or if the archive's name stops matching
`source.template.json`'s URL. That URL's file name, plus `.intoto.jsonl`, is
where publish-to-bcr expects the archive's attestation.

### Checking a release

After a release, check the archive's attestation with the GitHub CLI:

```fish
set ver 0.1.0
set tag v$ver
gh release download $tag -R wilderness-cloud/rules_elixir -p rules_elixir-$tag.tar.gz
gh attestation verify rules_elixir-$tag.tar.gz -R wilderness-cloud/rules_elixir \
    --signer-workflow bazel-contrib/.github/.github/workflows/release_ruleset.yaml \
    --source-ref refs/tags/$tag
```

Then run the registry's own check, including slsa-verifier, from a checkout of
`bazelbuild/bazel-central-registry` that has the version: the registry pull
request's branch, or `main` once it's merged. It builds the registry's tools
with Bazel.

```fish
bazel run //tools:bcr_validation -- --check=wilderness_rules_elixir@$ver
```
