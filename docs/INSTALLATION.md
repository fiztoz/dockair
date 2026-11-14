# Install DockAir for everyday use

## What is ready

`install.sh` is a local, per-user CLI installer for macOS 26+ on Apple Silicon. It installs a `dockair` command usable from any directory, supports upgrades and uninstall, and does not require `sudo`. It is **not** a signed/notarized `.pkg` or an all-users system installation. Guided setup can open Apple's official runtime download page and, with separate approval, install the Docker CLI through an existing Homebrew installation. It does not bootstrap Homebrew or perform privileged runtime installation.

Runtime requirements:

- The signed **Apple Container 1.7.x** distribution, with its `container` command on `PATH`. DockAir 0.21.0 uses the 1.7.x API; other runtime versions are not interchangeable.
- Docker CLI on `PATH` for Docker commands. Docker Desktop is not required.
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

The checks report **Ready / Missing / Incompatible / Stopped** for the toolchain, Apple Container and Docker CLI, after checking macOS/architecture. Source builds require actual Swift 6.2+ (not just an `xcrun` executable); the Swift compiler version is distinguished from `swift-driver`'s version. Prebuilt installs skip the toolchain check. Both the Apple CLI and the running API server must be compatible with 1.7.x. `--check` exits 0 when these prerequisites are ready and 1 otherwise; it does not check or create a running DockAir gateway. With `--binary PATH`, it also rejects a missing/empty payload.

Before optional changes, setup displays the report, then asks separately to:

1. Open Apple's official runtime release page if missing/incompatible, or the Xcode page if the source-build toolchain is unusable. Install there and rerun setup.
2. Install a missing Docker CLI with `brew install docker`, only when Homebrew already exists.
3. Start a compatible but stopped Apple service, with kernel downloads disabled.
4. Add the installed command to the supported shell's PATH.
5. Start the DockAir gateway using the default `~/.dockair` data/socket paths.
6. Create/select a Docker context for that socket, or select an existing matching context.

Each action needs its own **Yes**. Native dialogs default to **No**; Cancel, closing, timeout (120 s), or a dialog error is a refusal, not approval and not a reason to re-prompt through another UI. Terminal prompts accept only `y` or `yes`; Enter means No. Native dialogs are preferred when a GUI session is available. Otherwise a controlling terminal is used; without either, setup performs no optional actions. Default mode avoids dialogs in CI and headless runs, and uses terminal prompts rather than desktop dialogs over SSH. `--interactive` explicitly allows native dialogs without a terminal. `--non-interactive` disables all optional setup actions regardless of environment.

Declining runtime/Docker prerequisites still permits installing the binary for later use, with an explicit incomplete-setup message. An unusable source-build toolchain blocks compilation before the install prefix is written; a trusted prebuilt binary is the alternative. Uninstall never invokes guided setup. Keep `scripts/install-setup.sh` beside the root installer at that relative path.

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

## Diagnose XPC `Connection invalid`

This means DockAir could not connect to Apple's XPC service; it is not proof of damaged images or state. Check `container system status` first.

On 2026-11-11 this host reported `apiserver is not running and not registered with launchd`. Starting the already installed service with `container system start --disable-kernel-install --timeout 30` restored `dockair doctor` to `Runtime: ready (1.7.1, direct XPC)`. No reset, deletion or reinstall was necessary. Why the service had previously stopped was not established.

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

## Distribution readiness

This installer is suitable for a trusted local checkout or trusted prebuilt binary. A public one-download experience still needs an arm64 release artifact, authenticated checksums/signing and notarization, and clean-machine install/upgrade/uninstall verification. Optional login startup should be a separate, consented setting rather than a hidden side effect. Full Docker/Compose compatibility remains governed by [COMPATIBILITY.md](COMPATIBILITY.md), not by successful installation.
