# Install DockAir for everyday use

## Install a release on macOS

DockAir requires Apple Silicon and macOS 26 or later. Match the runtime to your DockAir version: **0.22.x** requires Apple Container **1.8.x**, and **0.21.0** requires **1.7.x**. Do not upgrade only one component; see [Upgrading from Apple Container 1.7.x](#upgrading-from-apple-container-17x).
Install the Docker CLI for Docker commands and the Compose and Buildx plugins
for their respective workflows. Prebuilt downloads run without Xcode.
[DockAir releases](https://github.com/fiztoz/dockair/releases)

Download the installer or per-user archive and `SHA256SUMS` from the same
release. With both assets present, run `shasum -a 256 -c SHA256SUMS` in the
download directory. With one asset, compare its `shasum -a 256` output to
that file's entry.

- **Mac installer.** Open the `.pkg` in Installer. The published 0.26.0 package does not contain Desktop. It installs the CLI at
  `/usr/local/bin/dockair` for all users and license notices at
  `/usr/local/share/doc/dockair/licenses`. Rerun Installer to upgrade.
  A release built with Apple signing configured ships a Developer ID signed,
  notarized `.pkg`. A file ending in `-unsigned.pkg` is a development preview
  that Gatekeeper rejects. After checking it against `SHA256SUMS`, allow it
  under **System Settings → Privacy & Security → Open Anyway**.
- **Per-user archive.** Extract the `.tar.gz`, open its top-level directory,
  and run `./install.sh`. It installs the bundled CLI at
  `~/.local/bin/dockair`. Use `./install.sh --check` for a prerequisite
  check or `./install.sh --with-pod` for the optional pod backend. Keep the
  extracted installer for `./install.sh --uninstall`. Stock Apple Container
  is the default. A browser download carries a quarantine attribute, and the
  preview CLI is not notarized, so macOS can refuse to run the installed
  command. Download with `gh release download` or `curl -LO` instead, or
  remove the attribute from the verified archive before extracting it:
  `xattr -d com.apple.quarantine DockAir-<version>-macos-arm64.tar.gz`.

After installation, run `dockair --version` and `dockair doctor`. Once the
Apple service is running, `dockair start` starts your per-user gateway.
Evaluate `dockair env` in the shell that should use the gateway.

## Install from a checkout

`install.sh` installs per user, supports upgrades and uninstall, and runs without `sudo`. Guided setup can open Apple's official runtime download page and, with separate approval, install the Docker CLI through an existing Homebrew installation.

Runtime requirements:

- The signed [Apple Container 1.8.0 distribution](https://github.com/apple/container/releases/tag/1.8.0), with its `container` command on `PATH`. This checkout requires the 1.8.x CLI and service.
- Docker CLI on `PATH` for Docker commands. Docker Desktop is not required.
- The Docker Compose plugin for `dockair compose` and `docker compose`, and the Buildx plugin for
  projects that build images through either Compose or `docker buildx`.
- macOS 26 or later and Apple Silicon, running as your normal account, not root.

Building from this checkout additionally needs Xcode with Swift 6.2+ and `make`. Installing a trusted prebuilt binary does **not** need Xcode, Swift, Node.js or npm. The source build may fetch missing Swift package dependencies. A missing Docker CLI is installed only after an explicit Yes to `brew install docker`; that action can download dependencies and update Homebrew. No Apple runtime or Xcode package is downloaded/installed automatically.

## Guided installation and prerequisite check

```sh
./install.sh                 # Guided in a terminal; no prompts in CI/headless use
./install.sh --interactive   # Explicitly request native Yes/No dialogs
./install.sh --terminal      # Terminal prompts instead of native dialogs
./install.sh --check         # Read-only checks; never prompts or installs
./install.sh --non-interactive  # Install without optional setup changes
```

The checks report **Ready / Missing / Incompatible / Stopped** for the toolchain, Apple Container and Docker CLI, after checking macOS/architecture. Source builds require actual Swift 6.2+ (not just an `xcrun` executable); the Swift compiler version is distinguished from `swift-driver`'s version. Prebuilt installs skip the toolchain check. Both the Apple CLI and the running API server must be compatible with 1.8.x. `--check` exits 0 when these prerequisites are ready and 1 otherwise; it does not check or create a running DockAir gateway. With `--binary PATH`, it also rejects a missing/empty payload.

Setup reports Compose and Buildx separately by running their Docker CLI version commands. These
optional checks leave the basic gateway readiness result intact. To use either plugin with Homebrew,
install its formula (`brew install docker-compose` or `brew install docker-buildx`). If Docker still
reports an unknown command, add Homebrew’s plugin directory to the existing `cliPluginsExtraDirs`
array in your Docker configuration. By default this file is `~/.docker/config.json`. When
`DOCKER_CONFIG` is set, it is `config.json` in that directory. Preserve existing entries.
The directory is the output of `brew --prefix` followed by `/lib/docker/cli-plugins`, normally
`/opt/homebrew/lib/docker/cli-plugins` on Apple Silicon. Verify with `docker compose version`
and `docker buildx version`. [Homebrew Compose formula](https://formulae.brew.sh/formula/docker-compose) · [Homebrew Buildx formula](https://formulae.brew.sh/formula/docker-buildx)

Before optional changes, setup displays the report, then asks separately to:

1. Open Apple's official runtime release page if missing/incompatible, or the Xcode page if the source-build toolchain is unusable. Install there and rerun setup.
2. Install a missing Docker CLI with `brew install docker`, only when Homebrew already exists.
3. Start a compatible but stopped Apple service, with kernel downloads disabled.
4. Add the installed command to the supported shell's PATH.
5. Start the DockAir gateway using the default `~/.dockair` data/socket paths.
6. Create/select a Docker context for that socket, or select an existing matching context.

Each action needs its own **Yes**. Native dialogs default to **No**; Cancel, closing, timeout (120 s), or a dialog error is a refusal, not approval and not a reason to re-prompt through another UI. Terminal prompts accept only `y` or `yes`; Enter means No. Native dialogs are preferred when a GUI session is available. Otherwise a controlling terminal is used; without either, setup performs no optional actions. Default mode avoids dialogs in CI and headless runs, and uses terminal prompts rather than desktop dialogs over SSH. `--interactive` explicitly allows native dialogs without a terminal. `--non-interactive` disables all optional setup actions regardless of environment.

Declining runtime/Docker prerequisites still permits installing the binary for later use, with an explicit incomplete-setup message. An unusable source-build toolchain blocks compilation before the install prefix is written; a trusted prebuilt binary is the alternative. Uninstall never invokes guided setup. Keep `scripts/install-setup.sh` beside the root installer at that relative path.

## Upgrading DockAir on Apple Container 1.8.x

**0.27.0 candidate (unreleased):** Quit Desktop before upgrading. The [unified installer](#unified-mac-installer-unreleased) updates Desktop and the system CLI together. If you also have a per-user CLI, check `type -a dockair` and `dockair --version` before restarting the gateway. Using a 0.26.0 gateway with the new app can cause Docker Hub image inspection to report that the resource changed.

DockAir includes experimental [isolated jobs](KUBERNETES.md#run-an-offline-job-in-a-separate-vm). Finish them or run `dockair k8s isolated-clean NAME` before downgrading. DockAir 0.23.0 and earlier can discard job ownership records when rewriting the cluster store. The Linux client remains a separate source build.

**Before rolling back from 0.26.0 or later:** Do not use 0.25.0 or older to change a cluster store containing [isolated volumes](KUBERNETES.md#keep-data-across-isolated-jobs). Older writers can discard their ownership records. Keep a compatible CLI and the original data directory until all jobs are cleaned up and any disk data you need is saved. Deleting a disk destroys its contents.

Restart the DockAir gateway after replacing the CLI so Desktop and the CLI use the updated gateway. `dockair start` does not wait for a stopped Apple service. For supervised foreground use, `dockair serve --wait-for-runtime` retries interrupted health connections without starting Apple Container. Finish isolated-job cleanup before rollback: 0.24.0 cannot preserve the new exit-code field.

DockAir 0.27.0 keeps existing single-node Kubernetes clusters. If you create a [two-node cluster](KUBERNETES.md#add-a-dedicated-worker), do not use DockAir 0.22.2 or older to manage clusters in the same data directory. Creating or deleting a cluster with the older CLI can erase the worker's ownership record and prevent the newer CLI from starting or deleting the two-node cluster.

## Upgrading from Apple Container 1.7.x

Get a compatible DockAir first: download the published 0.26.0 installer or archive, or run `make build` in an updated checkout. Keep the old DockAir binary and signed 1.7.1 installer available for rollback. Schedule downtime: stopping Apple's service stops running workloads. After checking for active containers, clusters and builds, stop DockAir and then Apple Container. Install the signed 1.8.0 package using macOS Installer and authenticate there. Do not reset the runtime or replace the kernel. Then start the new service:

```sh
container system start --disable-kernel-install --timeout 30
container system status     # both client.version and server.version must be 1.8.x
```

Install the new DockAir with the same method as the old one. The package and the other two put the command in different places, so mixing them leaves two copies:

- **Mac installer:** open the `.pkg`.
- **Archive:** run `./install.sh --non-interactive` in the extracted directory.
- **Checkout:** run `./install.sh --binary bin/dockair --non-interactive`.

```sh
dockair start
dockair doctor
```

To roll back, stop the gateway and service again before reinstalling the matching 1.7.1 package and previous DockAir binary. A package downgrade does not revert data changes.

## Install from this checkout

`./install.sh` builds the release executable and installs it under `~/.local`, with the command at `~/.local/bin/dockair`. You may approve the PATH step or add the printed line manually; for the default prefix and macOS's default zsh:

```sh
# Add this line to ~/.zshrc, then open a new terminal:
export PATH="$HOME/.local/bin:$PATH"
```

The installer prints a correctly quoted line for custom prefixes too. With approval, it adds a marked PATH block to `~/.zshrc` (zsh) or `~/.bash_profile` (bash), preserves existing contents, and keeps a unique private backup of an existing profile. It refuses symlinked/foreign profiles and conflicting blocks instead of overwriting them. Repeated setup does not duplicate an identical block. Unsupported shells receive manual guidance. Profiles are never sourced by the installer; the change applies to new terminals.

If you already built DockAir, reuse it without another build:

```sh
./install.sh --binary ./bin/dockair
```

For another **user-writable** prefix:

```sh
./install.sh --prefix "$HOME/Applications/DockAir" --binary ./bin/dockair
```

Use only a trusted binary. The installer's SHA-256 checks verify copy integrity and owned-file cleanup; they do not authenticate a downloaded release or replace macOS signing/notarization. No quarantine or Gatekeeper setting is changed.

## Opt in to LinuxPod from an installed command

Build and install the optional bundle from this checkout.

```sh
make pod-bundle
./install.sh --with-pod --non-interactive
```

For a prebuilt installation, put the matching `dockair-pod` directory beside
the executable and pass `--binary PATH --with-pod`. The installed helper needs
Python 3 on `PATH`, the stock ARM64 kernel and matching vminit image, and
local Linux/ARM64 service images. The bundle includes the signed supervisor
and compiled guest helpers. Stock Apple Container is the default backend.
To use the pod backend, select one project when starting its gateway.
[Compose setup](COMPOSE.md#start-a-shared-network-namespace-with-docker-compose)

For source development, set `DOCKAIR_POD_HOST` to the absolute path of a
matching checkout's `runtime/pod/host.py`. The source host imports neighboring
files and builds its supervisor from that package. Source builds require Swift
6.2+ with a macOS 26+ SDK and SwiftPM manifest sandboxing. Building the project
networking and live replacement helpers also requires Go 1.22+.
[Pod prerequisites](../runtime/pod/README.md#prerequisites) · [Compose pod example](../examples/compose-pod/README.md)

## Start the runtime and gateway

Guided setup starts services only after separate approvals. For manual startup, first check Apple's service:

```sh
container system status
```

If it is not running:

```sh
container system start
```

On a fresh machine Apple may ask to download its Linux kernel. To prohibit that download on an already provisioned machine, use `container system start --disable-kernel-install --timeout 30`; a missing kernel then needs separate provisioning, not a reset.

Start DockAir and check it:

```sh
dockair doctor
dockair start
dockair status
```

`dockair start` backgrounds the gateway so it remains available after the terminal closes. This installer does not install a login item or promise automatic startup after reboot. Recheck Apple's service and start DockAir again when needed. Builds additionally require Apple's builder (`container builder start`), which consumes VM resources and is not started by the installer.

### Point Docker at DockAir

For one terminal, without changing your saved Docker context:

```sh
unset DOCKER_CONTEXT
eval "$(dockair env)"
docker version
```

For persistent selection across terminals, explicitly create and select a context:

```sh
# Create only if this name is not already present. Inspect an existing
# context instead of silently changing its endpoint.
docker context create dockair --description "DockAir Swift gateway" \
  --docker "host=unix://$HOME/.dockair/docker.sock"
unset DOCKER_HOST DOCKER_CONTEXT
docker context use dockair
docker version
```

Context selection changes which daemon subsequent Docker commands use. Select your previous context to return to another Docker backend. Guided setup requires explicit approval before selecting a context, preserves an existing `dockair` context pointing elsewhere, respects the chosen Docker config directory, and never replaces `/var/run/docker.sock`. The prompt warns if the gateway is not ready: you may preconfigure the context, but Docker commands against it will fail until the gateway starts. `DOCKER_HOST`/`DOCKER_CONTEXT` in your terminal can override the saved selection; setup does not rewrite that environment.

### Use macOS Keychain for one registry

Docker selects the credential helper on the client. With
`docker-credential-osxkeychain` available on `PATH`, add an entry for
your registry under `credHelpers` in your Docker CLI `config.json`.
Keep any existing entries. Include the port when the registry uses one.

```json
{
  "credHelpers": {
    "registry.example.com": "osxkeychain"
  }
}
```

Run `docker login registry.example.com` with DockAir selected. Docker uses
the helper to save the credential in macOS Keychain and retrieve it for
subsequent pulls. Use `docker logout registry.example.com` to remove it.

On 2026-11-22 the Docker CLI and stock Apple Container 1.7.1 passed this
sequence against a private loopback HTTPS registry. An incorrect password
left the Keychain empty for that registry. A successful login created an
Internet password, a separate `docker pull --platform=linux/arm64` matched
the seeded OCI index, and logout erased the item. The helper then reported
the credential missing, and an independent HTTPS request with the test CA
received HTTP 401 for the private manifest.

To repeat from this checkout, start Apple Container, build `bin/dockair`
and use Go with the upstream `github.com/docker/docker-credential-helpers`
v0.9.3 module and its dependencies cached.

```sh
python3 scripts/verify-registry-credentials.py --dockair ./bin/dockair --challenge keychain
```

The case builds Docker's upstream osxkeychain command with a test startup
guard that disables Keychain dialogs, restricts helper actions and records
their names. A metadata check confirms the bound loopback port has no
existing item. Docker's temporary config selects the real helper only for
that authority. The test uses the current unlocked Keychain and removes
the synthetic credential. A live private Docker Hub run verified an existing
Linux AMD64 image and pushed and pulled back a new Linux ARM64 fixture.
The registry returned HTTP 401 for anonymous reads of both pinned images,
and Docker logout cleared the isolated Keychain entries. Private GHCR and
Amazon ECR repositories also passed an ARM64 push, a digest-pinned pull from
an empty local fixture cache, and login and logout with macOS Keychain. The
ECR check used an AWS-issued password in `ap-southeast-7`.
[GHCR and ECR verification](VERIFICATION.md#private-ghcr-and-ecr-with-macos-keychain)

A separate local Keychain run pulled both an index by digest
and a standalone ARM64 manifest by digest and verified each against the
local image store. [Live Docker Hub results](VERIFICATION.md#live-private-docker-hub-push-and-pulls) · [Local manifest pin results](VERIFICATION.md#private-manifest-pins-and-testcontainers-socket-selection)

Local results from the original check are in
`.build/temp/registry-keychain.OBiWgGlF/verified.log` and
`.build/temp/registry-keychain.OBiWgGlF/keychain-postflight.log`.

### Verify a pull from a private registry

Use Node.js 26, a running DockAir gateway, and the `docker` and Apple
`container` CLIs on your `PATH` alongside your pull-authorized credential
helper. Set `PRIVATE_IMAGE` to a repository and its exact manifest or index
digest, including the registry host. The default platform is `linux/arm64`.
For a Linux AMD64 image, add `--platform linux/amd64` to the command below.
Set `REGISTRY_HELPER` to the suffix of your configured helper, such
as `osxkeychain` for Docker Hub or GHCR, or `ecr-login` for private ECR.
If your Hub helper uses a device-login refresh token, start DockAir with its
documented [ORAS token support](COMPATIBILITY.md#deliberate-limits).

```sh
node scripts/verify-private-pull.mjs --image "$PRIVATE_IMAGE" \
  --helper "$REGISTRY_HELPER" --socket "$HOME/.dockair/docker.sock"
```

Run once per authorized provider. Supported names include
`docker.io/OWNER/IMAGE@sha256:…`, `ghcr.io/OWNER/IMAGE@sha256:…` and
`ACCOUNT.dkr.ecr.REGION.amazonaws.com/REPOSITORY@sha256:…`. The check
first tries an anonymous manifest read, including the provider's anonymous
Bearer exchange when challenged. It then pulls through the selected socket
and verifies the repository digest and architecture. For an index pin it
compares the requested digest with the imported root. Apple wraps a standalone
manifest in a local index. For that case the verifier runs
`container image inspect` on the exact pinned reference, matches its index identity with
DockAir, and checks the selected Linux platform's manifest digest inside it. The Apple CLI
must use the same local image store as the gateway. The verifier's temporary Docker
configuration permits a helper lookup only for that image's registry.
**The requested image remains in the Mac's shared Apple Container cache.**
The command performs no registry writes, login, logout or image removal.
A successful run prints a JSON receipt for that provider.

## Diagnose XPC `Connection invalid`

This means DockAir could not connect to Apple's XPC service; it is not proof of damaged images or state. Check `container system status` first.

On 2026-11-11 this host reported `apiserver is not running and not registered with launchd`. Starting the already installed service with `container system start --disable-kernel-install --timeout 30` restored `dockair doctor` to `Runtime: ready (1.7.1, direct XPC)`. No reset, deletion or reinstall was necessary. Why the service had previously stopped was not established.

Once `container list --all` works, check `docker ps -a` and `docker network ls`. On DockAir 0.22.0, `dockair status` can say `ready` while those commands still fail with `Connection invalid`. In that case, restart just the gateway with `dockair stop && dockair start`. DockAir 0.22.1 and later reconnect on the next call. For containers whose start times Apple lost, it uses saved history to distinguish previously started workloads from new ones and can restart eligible `always` and `unless-stopped` workloads. An unobserved exit is not proof of failure. Check which containers stopped before restarting workloads; do not blindly repeat a failed create or delete.

If `container system status` says running but direct `container list --all` still fails, retain the error and investigate Apple's service logs. Do not assume every XPC error has the same cause or use a destructive reset as the first repair.

## Diagnose `service DNS helper did not become ready`

If this error says `the host cannot send to <address>`, the Mac refused to send traffic to the container network. Check for a connected VPN first: `netstat -rn -f inet | grep ^default` lists a `utun` interface first while one is active. A corporate VPN that blocks local-network access refuses every host-to-container send with `Broken pipe`. Disconnect it, or ask its administrator to allow local network access, then retry. DockAir and Apple Container state do not need repair. See [service DNS](SERVICE_DNS.md#recovery-and-resolver-files).

## Upgrade and uninstall

Rerun the installer with the **same prefix** to upgrade. Installation stages and hashes the payload before switching the active binary via an atomic symlink rename. A running gateway keeps its old executable until restarted:

```sh
./install.sh
# Briefly disconnects clients from the gateway; containers keep running.
dockair stop
dockair start
```

For a prebuilt upgrade, pass `--binary` again. Use `--non-interactive` to suppress setup prompts during scripted upgrades. Guided setup never automatically restarts an already-running gateway. Keep this installer and its setup helper with the binary; the installer is also the uninstall entry point:

```sh
dockair stop  # if running; stop before removing its command
./install.sh --uninstall
# Custom installations must pass their original --prefix as well.
```

Uninstall removes only the installer-owned command link, current pointer, receipt and verified receipt-recorded payloads. It preserves `~/.dockair`, containers, images, volumes, build cache, Docker contexts and shell profiles. Unknown or modified files are preserved or cause a refusal rather than a broad deletion. Abandoned staging directories from an uncatchable interruption are preserved; a stale installer lock requires confirming that no installer is running before manually removing that exact lock directory. Do not delete the whole prefix to clear a lock.

Remove an added PATH line or saved Docker context yourself if no longer wanted. No native services are stopped by uninstall.

### Unified Mac installer (unreleased)

The package built by this checkout installs `/Applications/DockAir.app` and `/usr/local/bin/dockair` together. To use LinuxPod, select **Optional LinuxPod helpers** in Installer; these go in `/usr/local/libexec/dockair-pod`. Select the option again on upgrades to update existing helpers. Leaving it unchecked does not uninstall previously installed helpers. Check `type -a dockair` if you also have a per-user installation. The archive does not install Desktop.

Quit Desktop before upgrading. The package does not configure the gateway, change Docker contexts, install Apple Container or Docker CLI, or start services. The preinstall scripts reject linked destinations and require matching receipt entries for existing app, command, license and helper locations. Existing app, license and helper directories must not contain symbolic links. They do not prove that an already receipted file hasn't been replaced. Check conflicts yourself before continuing; do not delete an unrelated installation.

For a system package, `pkgutil --files io.github.fiztoz.dockair` lists the installed files. Check `pkgutil --files io.github.fiztoz.dockair.pod` separately if helpers were installed. Quit Desktop and remove only the verified package-owned app and helpers, then forget the optional receipt if removed. Do not remove user data or Apple resources. To remove it, stop your gateway, remove the package-owned CLI and license directory, and forget its receipt with `sudo pkgutil --forget io.github.fiztoz.dockair`. Check the receipt and the CLI path first if another installation has replaced the command.

Maintainers can build preview installers and create draft GitHub releases using the [release workflow](RELEASING.md).
