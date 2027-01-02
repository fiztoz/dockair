# Release DockAir

The **Release DockAir** workflow builds the Apple Silicon CLI for macOS 26 or
later, runs the offline test suites, and produces a macOS Installer package,
a per-user archive and `SHA256SUMS`. The archive includes the opt-in pod bundle.
The unified system package in this checkout installs Desktop and the CLI together, with LinuxPod helpers as a separate opt-in choice. The archive remains CLI-only with optional helpers. [Installation guide](INSTALLATION.md#install-a-release-on-macos)

For local CLI-only `.pkg` builds, omit both `--app` and `--pod`. The package still checks the CLI and license destinations before installation. It does not check or install the app or helper bundle. Both hosted release paths use the unified package.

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
The standard `xcode-27` runner builds with Xcode 27.2 and targets macOS 26.
A separate `macos-26` runner downloads the artifacts, verifies their recorded
checksums, and runs both copies of the CLI before a draft can be created.
On that Mac the workflow also validates the installer requirements, installs
the archive under a temporary home and prefix, runs the installed command,
repeats the install, opts into the bundled pod, and uninstalls it.

The same disposable Mac runs `scripts/release/verify-installation.ts`. This is a release check, **not a general-purpose uninstaller**. Do not run it on a working Mac. It requires a GitHub-hosted Apple Silicon runner and performs these checks:

1. Require both DockAir receipts and all four destinations to be absent. Test an unmanaged app and a linked CLI separately. Each must trigger the matching preinstall refusal without replacing the fixture or installing anything else. Exit 1 alone is insufficient. The verifier checks the exact path in Installer output or up to 1 MiB of new entries in the disposable Mac's `/var/log/install.log` for that invocation. It reports the source or fixed diagnostic categories, not raw log text.
2. Install the candidate with default choices. Verify Desktop and the CLI without helpers. Reinstall with helpers enabled and check the helper receipt, checksums and executable.
3. Check installed paths against the receipts and expanded payloads before removing files and empty package directories, then forget the corresponding receipts. Confirm the destinations and receipts are absent.
4. Install the pinned earlier CLI-only package, check its version and receipt, then install the candidate directly over it. Verify the upgraded CLI, licenses, Desktop and receipt, then repeat removal. A marker in the runner's `~/.dockair` must survive throughout.

For each new candidate version, update `baseline()` and its tests with the previous published package version and independently verified SHA-256. The 0.26.0 development preview uses v0.25.0; 0.27.0 uses v0.26.0. Both baselines are unsigned CLI-only packages. Review the asset name and expected components when moving to a signed or unified baseline. A missing pin, failed download or mismatch stops verification; there is no fallback to a same-version reinstall.

Native application and template runs are recorded
separately. [Verification record](VERIFICATION.md)

## When a preview cannot acquire a Mac

Inspect the package job before retrying. GitHub cancelled [preview 52193586908](https://github.com/fiztoz/dockair/actions/runs/52193586908)
before any step ran. A job cannot recover its own runner allocation failure.
From a checkout of the current main commit, use Bun and an authenticated GitHub CLI:

```sh
bun scripts/release/retry-preview.ts RUN_ID
bun scripts/release/retry-preview.ts RUN_ID --apply
```

The first command is read-only. The second requests a single rerun of the
unassigned package job and its dependent checks. At most three attempts per
run, including the original. Only manual previews of this repository's current
main SHA qualify. The helper requires zero steps, no assigned runner and the
exact allocation failure. It allows only the accompanying macOS ARM64 capacity
notice seen on [this job](https://github.com/fiztoz/dockair/actions/runs/52256643028/attempts/1).
Never run concurrent retries. After a request timeout check Actions before
trying anything else. A refused retry requires investigation, not a fresh
workflow dispatch to reset the counter.

### When only the installer could not acquire a Mac

If packaging succeeded but the **macOS 26 installer** job never acquired a runner,
use the separate installer mode from a checkout of current `main`:

```sh
bun scripts/release/retry-preview.ts RUN_ID --installer
# After checking the printed job, artifact name, ID and SHA-256 against Actions:
bun scripts/release/retry-preview.ts RUN_ID --installer --apply 'JOB_ID:ARTIFACT_ID:sha256:HEX_DIGEST'
```

Copy the complete value after `Confirmation:` from the dry run. The digest is
GitHub's artifact archive digest, not a checksum of the individual installer.
The helper requires an unsigned package, a skipped draft, and exactly one
unexpired upload from the same run, commit and package upload step. GitHub can
assign a new job ID to a carried package; its artifact keeps the original build
attempt suffix. The helper checks the prior attempt and rechecks artifact
metadata before requesting only the failed verifier job. The verifier still
downloads the original named artifact and checks its contents on macOS 26.

The three-attempt budget is **shared** with packaging. Do not run concurrent
retries: GitHub does not atomically bind a rerun to the inspected metadata.
If the request times out, inspect Actions rather than repeating it. Neither
mode accepts tagged releases, signing jobs, actual build or installer failures,
or a completed successful preview. No verification gate is bypassed.

Keep packaging on Xcode 27.2. The alternate macOS 26 build [timed out after
compilation began](https://github.com/fiztoz/dockair/actions/runs/52256643028/attempts/2):
147 core files completed, but not `ImageImport.swift`. This is not an allocation
failure. Do not switch compilers, retry test failures, substitute local assets
or move tags to bypass verification. The separate macOS 26 **installer** job
uses the built downloads and does not compile the package.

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

1. Set `dockAirVersion` in `Sources/DockAirCore/Version.swift`, check the
   installer upgrade pin above and update the user-facing version and
   compatibility notes for the release. Merge the
   intended changes to `main` and check the unsigned preview.
2. To distribute a Developer ID signed and notarized installer, configure the
   signing settings below. With signing unset, version tags produce an
   explicitly labelled unsigned draft.
3. Only after release authorization, confirm that `HEAD` is the reviewed `main`
   commit that passed CI and the unsigned preview. For 0.27.0, verify the
   preview upgraded the published 0.26.0 package. Pushing the matching tag
   authorizes the protected signing job; do not use a test tag.

   ```sh
   git tag -a v0.27.0 HEAD -m 'DockAir 0.27.0'
   git push origin refs/tags/v0.27.0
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

Start locally with an active Apple Developer Program membership. For locally managed certificates, the Account Holder can [create Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates). Check Keychain Access → My Certificates first. Reuse a valid identity with its private key if available; a downloaded certificate alone cannot replace a missing key. Otherwise create a certificate signing request on the signing Mac, request **Developer ID Application** (app, CLI and supervisor) and **Developer ID Installer** (distribution package), then install the issued certificates on that Mac. Check for a private key under both identities. Do not use Apple Development or Mac App Distribution certificates.

### Desktop signing from a checkout

For a trusted checkout, set `APPLE_TEAM_ID` and the full `APPLE_APPLICATION_IDENTITY` locally as described below. Run `make desktop-app-developer-id`. It signs with Hardened Runtime and an Apple timestamp, checks the team and certificate type and writes `bin/developer-id/DockAir.app`. It does not notarize, publish or replace existing output. The default `make desktop-app` produces an ad-hoc test bundle instead. The release workflow builds its own bundle from the transferred executable; never substitute either local output.

For local [notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution), use `xcrun notarytool store-credentials DockAir` interactively on your Mac with an app-specific password, not your primary password. Keep credentials in Keychain. Only when you intend to send the signed app to Apple, run these commands in a fresh output location:

```sh
cd bin/developer-id
ditto -c -k --keepParent DockAir.app DockAir-submit.zip
xcrun notarytool submit DockAir-submit.zip --keychain-profile DockAir --wait
```

Check for **Accepted** in the result. Stop on any other status. Only after acceptance:

```sh
xcrun stapler staple DockAir.app
xcrun stapler validate DockAir.app
spctl --assess --type execute --verbose DockAir.app
ditto -c -k --keepParent DockAir.app DockAir-notarized.zip
```

### Tagged Desktop, CLI and installer signing

Review tag protections and who can modify the release workflow before authorizing hosted signing. Anyone who can run arbitrary code with signing secrets could use the private keys. Never commit exports, passwords or credentials. Configure the signing switch last.

Before enabling hosted signing:

1. Protect release tags matching `v*` against unauthorized creation, updates and deletion. Require review of changes to the workflows, release scripts and build inputs. Verify the tagged revision is a reviewed commit on main.
2. Create **Settings → Environments → production-signing** before storing credentials. Allow only tags matching `v*`, not branches, and disable administrator bypass. In the automated model the release owner alone may create those tags and nobody can move or delete them. There is no separate deployment approval: creating the tag authorizes use of the environment. Require a trusted independent reviewer if that model is not appropriate.
3. Store **all seven `APPLE_` settings as environment secrets**, not variables or repository or organization secrets. Use secrets even for the certificate identities and team ID to avoid printing plain values in Actions step logs. Signing certificates in distributed products still identify the developer. Verify the selected team and local signing first. Do not export or upload any credential without explicit authorization.
4. Set **only** `RELEASE_SIGNING` as a repository Actions variable, last. Unset means `unsigned`. In `developer-id` mode an unprotected tag, skipped or failed signing, missing credentials or rejected notarization must not produce a draft. Manual previews remain unsigned.

Before tagging, check the exact commit on `main`, changes to the signing code, the completed CI and unsigned preview runs and their inputs. A tag restriction alone does not verify commit ancestry. The digest binds the handoff to that build; it does not establish the build itself is trustworthy.

| Setting | Type | Value |
| --- | --- | --- |
| `RELEASE_SIGNING` | Variable | `developer-id` |
| `APPLE_APPLICATION_IDENTITY` | Secret | Full `Developer ID Application: … (TEAMID)` identity |
| `APPLE_INSTALLER_IDENTITY` | Secret | Full `Developer ID Installer: … (TEAMID)` identity |
| `APPLE_TEAM_ID` | Secret | Apple Developer team ID |
| `APPLE_CERTIFICATES_P12_BASE64` | Secret | Single-line Base64 of a password-protected PKCS#12 export containing both certificates and private keys |
| `APPLE_CERTIFICATES_PASSWORD` | Secret | Password for the export |
| `APPLE_ID` | Secret | Apple ID authorized to submit for this team |
| `APPLE_APP_PASSWORD` | Secret | App-specific password for notarization |

For Developer ID tags the build job stages a short-lived signing-input ZIP containing the Desktop executable, CLI, pod bundle and notices, with no keys. This intermediate artifact is not a distribution. The separate signing job checks out the tested commit, downloads the exact input artifact by ID, checks the ZIP checksum, version, revision and file set, and uses the staged licenses rather than fetching dependencies. The signing job must not run the downloaded programs. Signing and package assembly still depend on trusted code from the reviewed commit.

The signing step imports the identities into a temporary runner keychain,
signs the CLI and pod supervisor with the hardened runtime, preserves the
supervisor's virtualization entitlement, and regenerates the pod checksums.
It submits the CLI and supervisor, then signs, notarizes and staples Desktop before building and submitting the signed unified installer. The installer is
stapled and checked before the release checksums are written. Only the
draft-release job has write access to repository contents. The independent macOS 26 job checks the expected signing mode and, for signed builds, the stapled installer and matching Developer ID application signatures before running the CLI. It checks Desktop stapling, team and Gatekeeper assessment before installation. The workflow does not use the local notarization profile. These hosted changes are unverified until run on GitHub.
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
/bin/bash scripts/release/build-desktop-app.sh .build/release/dockair-desktop "$version" "$output/DockAir.app"
scripts/release/build-pkg.sh --binary bin/dockair --app "$output/DockAir.app" --pod bin/dockair-pod --version "$version" --output "$output/DockAir-$version-macos-arm64-unsigned.pkg"
scripts/release/package.sh "$version" bin/dockair "$output" bin/dockair-pod
scripts/release/verify-assets.sh "$version" "$output"
```
