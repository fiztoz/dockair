# Release DockAir

The **Release DockAir** workflow builds the Apple Silicon CLI for macOS 26 or
later, runs the offline test suites, and produces a macOS Installer package,
a per-user archive and `SHA256SUMS`. The archive includes the opt-in pod bundle.
The system package installs the stock CLI. [Installation guide](INSTALLATION.md#install-a-release-on-macos)

## Run a preview

Select `main` under **Actions → Release DockAir → Run workflow**, or start the
preview with the GitHub CLI.

```sh
gh workflow run release.yml --ref main
```

Download the artifact from that run. A manual preview always produces an
unsigned installer ending in `-unsigned.pkg`, even when signing credentials
are configured. Its files are available to people with Actions access to the
repository. Manual previews create neither a release nor a Git tag.

The workflow runs `make check`, the Python pod tests, and `make pod-bundle`.
CI and packaging default to `macos-26` with Xcode 26.4.1 and target macOS 26.
A separate `macos-26` runner downloads the artifacts, verifies their recorded
checksums, and runs both copies of the CLI before a draft can be created.
On that Mac the workflow also validates the installer requirements, installs
the archive under a temporary home and prefix, runs the installed command,
repeats the install, opts into the bundled pod, and uninstalls it.
The disposable runner then installs the verified `.pkg` with macOS Installer
and checks the installed CLI and package receipt against the release version.
Native application and template runs are recorded
separately. [Verification record](VERIFICATION.md)

## When GitHub cannot assign a Mac

Inspect the failed job, not just the workflow conclusion. In [preview
52193586908](https://github.com/fiztoz/dockair/actions/runs/52193586908),
GitHub cancelled packaging four times with no runner, no steps and an explicit
hosted runner allocation error. Increasing a step timeout cannot fix that.

By contrast, [run 52216737720](https://github.com/fiztoz/dockair/actions/runs/52216737720)
obtained a Mac but timed out after Swift 6.3.3 had reported type-checking and
concurrency errors. Check the first compiler diagnostics, not just the last
annotation. [Run 52221070633](https://github.com/fiztoz/dockair/actions/runs/52221070633)
no longer showed those errors but stalled in the same compiler batch, as did
[run 52245035708](https://github.com/fiztoz/dockair/actions/runs/52245035708)
with a solver time limit. Hosted debug checks compile DockAirCore one file at
a time per frontend. In [run 52250448319](https://github.com/fiztoz/dockair/actions/runs/52250448319),
146 of 147 core files finished; only `ImageImport.swift` did not. This isolates
the file, not a specific expression. The 30-minute test step limit and release
compilation flags are unchanged.

For a failed **manual preview** on the current main commit, use an up-to-date
checkout, Bun and an authenticated GitHub CLI. Inspect first, then request at
most one retry per invocation after capacity recovers:

```sh
bun scripts/release/retry-preview.ts RUN_ID
bun scripts/release/retry-preview.ts RUN_ID --apply
```

The helper checks the run, SHA, unassigned package job, zero steps and exact
allocation annotation. Only GitHub’s accompanying macOS ARM64 capacity notice
(as on [attempt 1](https://github.com/fiztoz/dockair/actions/runs/52256643028/attempts/1))
is also accepted. It refuses attempt four, tag pushes, other failures and
partial listings. Only the package job and its downstream checks rerun. If the
request times out, inspect Actions before doing anything else. Never run two
retry helpers concurrently.

To switch pools, a maintainer can set the **repository Actions variable**
`DOCKAIR_BUILD_RUNNER` to `xcode-27` (Xcode 27.2). Clear it to return to
`macos-26` (Xcode 26.4.1). No raw variable is used as a runner label. Start a
fresh preview after switching; rerunning an old commit uses its old workflow.
Keep the choice fixed through candidate CI, preview and tag. Require passing
CI and preview on the same commit and toolchain before tagging. A runner
switch does not change the independent macOS 26 installation requirement.

If both pools are unavailable, keep the local builds for testing only and
wait for hosted verification. Do not upload local substitutes or move a tag.
For an already tagged job, inspect the failed job and tag SHA manually before
retrying; the helper cannot trigger signing or publication.

## Recheck an existing preview

To repeat the macOS 26 download and installer checks without rebuilding, run
**Actions → Verify release installer → Run workflow** and enter the release
workflow's numeric run ID. The source must be a non-expired artifact from a
release workflow run on the default branch. For example:

```sh
gh workflow run verify-installer.yml --ref main -f run_id=46780487298
```

This runs the verifier from the selected branch against the original uploaded
files. The job logs identify the commit used to build those files.

## Create a release

1. Set `dockAirVersion` in `Sources/DockAirCore/Version.swift` and update the
   user-facing version and compatibility notes for the release. Merge the
   intended changes to `main` and check the unsigned preview.
2. To distribute a Developer ID signed and notarized installer, configure the
   signing settings below. With signing unset, version tags produce an
   explicitly labelled unsigned draft.
3. Tag the tested commit with `v` followed by its three-part version. For the
   current source version, run these from the tested checkout.

   ```sh
   git tag -a v0.24.0 HEAD -m 'DockAir 0.24.0'
   git push origin refs/tags/v0.24.0
   ```

4. The tag workflow verifies the binary version and tag target, checks the
   assets, and creates a **draft** on the repository's Releases page. A rerun
   can refresh the same draft. Published releases remain immutable to this
   workflow.
5. Review the release notes and test the candidate on a separate Apple
   Silicon Mac. For a public installer, verify the Developer ID signature and
   stapled ticket, then install, upgrade from the previous version when
   applicable, and run `dockair doctor` with Apple Container 1.8.x installed.
   Publish the reviewed draft from GitHub Releases.

Changes to repository visibility are a separate owner action. Before making
the repository public, review source history, historical Actions logs and
artifacts, and private-registry examples for information you intend to share.
Confirm private vulnerability reporting is available as described in
`SECURITY.md`. [GitHub repository visibility](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/managing-repository-settings/setting-repository-visibility)

## Configure Apple signing

Under **Settings → Secrets and variables → Actions**, set the following for
tagged builds. The unconfigured default is `unsigned`. Selecting
`developer-id` makes a missing credential or rejected notarization fail the
build.

| Setting | Type | Value |
| --- | --- | --- |
| `RELEASE_SIGNING` | Variable | `developer-id` |
| `APPLE_APPLICATION_IDENTITY` | Variable | Full `Developer ID Application: … (TEAMID)` identity |
| `APPLE_INSTALLER_IDENTITY` | Variable | Full `Developer ID Installer: … (TEAMID)` identity |
| `APPLE_TEAM_ID` | Variable | Apple Developer team ID |
| `APPLE_CERTIFICATES_P12_BASE64` | Secret | Single-line Base64 of a password-protected PKCS#12 export containing both certificates and private keys |
| `APPLE_CERTIFICATES_PASSWORD` | Secret | Password for the export |
| `APPLE_ID` | Secret | Apple ID authorized to submit for this team |
| `APPLE_APP_PASSWORD` | Secret | App-specific password for notarization |

The tagged build imports the identities into a temporary runner keychain,
signs the CLI and pod supervisor with the hardened runtime, preserves the
supervisor's virtualization entitlement, and regenerates the pod checksums.
It submits the binaries and signed installer to Apple. The installer is
stapled and checked before the release checksums are written. Only the
draft-release job has write access to repository contents.
[Apple Developer ID distribution](https://developer.apple.com/developer-id/)

## Build and check the unsigned downloads locally

From the checkout on an Apple Silicon Mac with Xcode, Node 26, Bun, Go and
the Docker CLI installed, use a new output directory. Check that
`docker compose version` and `docker buildx version` both work so the
offline tests can exercise those clients. [Docker CLI plugin setup](INSTALLATION.md)

```sh
make check
python3 -B -m unittest discover -s runtime/pod
make pod-bundle
version=$(bin/dockair --version)
output=$(mktemp -d)
scripts/release/build-pkg.sh --binary bin/dockair --version "$version" --output "$output/DockAir-$version-macos-arm64-unsigned.pkg"
scripts/release/package.sh "$version" bin/dockair "$output" bin/dockair-pod
scripts/release/verify-assets.sh "$version" "$output"
```
