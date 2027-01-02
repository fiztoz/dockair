# DockAir Desktop and Orchard

DockAir Desktop is an independent SwiftUI app. Build it from this checkout or use the [unreleased 0.27.0 unified installer](INSTALLATION.md#unified-mac-installer-unreleased). Published v0.26.0 does not include it. On macOS 26+ with a running DockAir gateway and the Docker CLI:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
dockair status
make desktop-app
open bin/DockAir.app
```

The local build uses an ad-hoc signature with Hardened Runtime, not a Developer ID signature. Move an existing output aside before rebuilding. For development without a bundle, run `xcrun swift run dockair-desktop`. For a separate distribution build see [Developer ID setup](RELEASING.md#configure-apple-signing). Neither target installs the app, starts the gateway, or requires Orchard.

By default this opens the local gateway at ~/.dockair/docker.sock. To select another gateway, set DOCKAIR_HOME to its absolute data directory. Set DOCKAIR_DOCKER to the absolute Docker CLI path if it is not in /opt/homebrew/bin or /usr/local/bin. The client supplies an explicit Unix host; changing Docker contexts or DOCKER_HOST does not retarget the app.

## Overview and menu bar (unreleased)

Use **Edit → Find… (⌘F)** or click the toolbar search field to filter Overview, Compose, Images, Volumes or Networks. Press Escape to clear the filter. On screens without inventory search, such as container details and Kubernetes, Find… does nothing. See the [keyboard verification checklist](VERIFICATION.md#desktop-keyboard-checklist-unreleased) for the remaining interactive checks.

The window opens on **Overview**. Across all workspaces, the Containers sidebar distinguishes a pending check, unavailable inventory and a successful empty result. For error details and a manual retry, choose Overview. Search by name, image or any part of the container ID. The counts cover the whole inventory, not just search results. Stopped counts created and exited containers; paused, restarting and unrecognized states appear under Other. An unavailable inventory is not an empty one.

Select a row for details. Returning to Overview stops detail polling. Changing the selected container invalidates pending validation, even if you immediately return. An action already sent can still complete. A Compose batch stops before sending the next action if the container selection changed. If the selected container disappears, DockAir returns to Overview rather than following a same-name replacement. Use **⌘R** to refresh. The menu bar shows the last successful inventory count and check time, not a continuous health signal. Use **Refresh** for a new snapshot or **Open DockAir** to show the window. Quitting the app does not stop the gateway.

Select a DockAir container to see its state, full ID, CPU percentage (can exceed 100%), memory in MiB and the last 200 log lines, capped at 256 KiB of combined output. Standard output and error are collected separately, not chronologically merged. The app polls about two seconds after each refresh and keeps up to 90 samples for the current selection. It does not request unsupported log timestamps. Confirm Start or Stop only for the intended container. The app looks up its identity and state again before sending the action. It does not control Kubernetes nodes, isolated jobs, cloud VMs or unrelated Apple containers.

## Live logs and shell (unreleased)

Select a running container. **Follow** starts with the last 200 lines, then displays new output until the stream ends or you choose **Stop Following**. **Snapshot** disconnects and resumes periodic log reads. Statistics still refresh while following. Live output is plain text in arrival order, not a timestamped merge. Turn off **Auto-scroll** to read older output; the buffer retains at most 256 KiB of input bytes.

**Open Shell** asks before running `/bin/sh` in the selected container. It must already have that shell. Send one line at a time (up to 1,024 UTF-8 bytes); **Ctrl-C** and **Ctrl-D** send interrupt and EOF characters. This is line input with a guest TTY, not a full-screen terminal emulator. Input is visible: never type secrets. Commands can change mounted files. Use `exit` to end the shell normally. **Disconnect** cancels the local client, not necessarily every guest process.

Changing selection clears output. Observed stops, renames, missing containers or failed inventory checks close the session. There is no automatic reconnect or command replay. The check and Docker request are separate; a restart of the same ID between observations may go unnoticed.

## Kubernetes (unreleased)

Choose **Kubernetes**, then a DockAir cluster. **⌘R** refreshes the snapshot. The control plane and worker indicators describe native VM state. Select **Nodes** for Kubernetes readiness, or browse namespaces, Pods, Deployments, Services, persistent volumes and claims. The namespace picker applies only to namespaced resources. If your namespace disappears, choose another explicitly. The log title uses the namespace of the verified Pod. Recorded isolated jobs and named disks reflect saved ownership records, not verified live availability or Kubernetes volumes.

Select **Logs** on an ordinary Pod and choose a container to read up to 200 lines and 256 KiB. This is a snapshot, not a stream. Logs may contain sensitive application output. Use the CLI for isolated job logs. The app uses the selected control-plane VM's administrative configuration, not your Mac's current Kubernetes context. It expects Apple Container at `/usr/local/bin/container` or an absolute `DOCKAIR_CONTAINER` path.

**Diagnose** runs the read-only doctor. **Repair** asks you to confirm the cluster name and native ID before attempting start recovery and networking repairs. It can interrupt traffic. An unverified cluster cannot be queried or repaired. No cluster creation, deletion, add-on installation or arbitrary manifests are available here.

## Compose projects (unreleased)

Select **Compose** to see existing projects, services and replicas, including stopped containers. The list refreshes every five seconds or with **⌘R**. Health appears when Docker reports it. Select a replica for its individual logs, metrics and shell. One-off runs and projects with no service containers do not appear.

Use **Project** or **Service** to start created or exited containers, stop or restart running ones, or remove an entirely exited selection. Check the full IDs in the confirmation sheet. Removal deletes writable layers but retains networks and volumes. If labels are incomplete or inconsistent, the project header explains the first reason actions are unavailable, such as duplicate replica numbers or different configuration hashes within a service. It does not display the recorded paths or hash values.

Desktop does not read Compose files or environment files. Missing YAML does not prevent managing existing containers, and edits to YAML are not detected or applied. Use the Compose CLI for dependency ordering, builds, recreation or project teardown. Labels are not proof of origin. Actions run one at a time and stop at the first mismatch or failed request. Earlier actions are not rolled back. Refresh before trying again.

## Manage resources (unreleased)

Select a container and open **Actions** for **Inspect**, **Restart** (running) or **Remove** (created or exited). Inspect shows selected fields, including guest mount destinations, not raw environment, command arguments or host paths. Container removal drops the writable layer without requesting volume deletion.

Use the sidebar for **Images**, **Volumes** and **Networks**. Select a row to inspect it, and use **⌘R** for a new snapshot. Changes require confirmation. Missing or malformed image reference arrays cannot authorize deletion. After any error, refresh before trying again: the gateway may have completed the operation even if the reply was lost.

- **Images:** one row per full ID. Inspect lists aliases. Docker Hub images need a 0.27.0 or later gateway; with an older one, inspecting them reports that the resource changed. Enter a repository and optional tag for **Pull** or **Tag Selected**. Either can replace a tag. Removal uses the ID and is restricted to a single matching tag and at most one digest. The Apple image store is shared; removal affects other clients too. Do not retag during removal: a reference added between inspection and removal by ID could also be removed.
- **Volumes:** create local volumes by name. Removal permanently deletes data and is offered only for local volumes with a Desktop UUID label, no custom options and no Compose project label. The marker helps detect replacement, not prove ownership. Docker deletes by name; avoid concurrent changes from another client.
- **Networks:** create ordinary bridge networks. Inspect a user network to connect a created, never-started container. **Live endpoints** counts active connections only. Created and stopped containers can still reserve the network. Desktop offers **Remove** only when the gateway lists the network as unused, and checks again after confirmation. The default bridge and Compose project networks are read-only here. Disconnect is unsupported; recreate the container with the required networks instead.

The client never requests force removal or pruning. Reinspection narrows races but cannot make separate Docker calls atomic. CLI requests are bounded; a timed-out pull may still complete.

## View in Orchard

If you have a compatible [Orchard](https://github.com/andrew-waters/orchard) installed at /Applications/Orchard.app, select **View in Orchard**. The app looks for a single native container with the matching `io.dockair.id` label and opens [Orchard’s container URL](https://github.com/andrew-waters/orchard/blob/main/Orchard/Services/DeepLink.swift) in that specific application. A Docker rename does not necessarily change the native ID. Missing, ambiguous and unsafe identities are refused. The handoff sends only the native ID; it does not share the Docker socket, launch a service or configure Orchard. Use DockAir for changes so its ownership records stay consistent.

The desktop model, including logs, stats, stop/start and link resolution across a rename, was tested with a real private gateway. Launch and navigation in Orchard itself have not been verified. For a manual check, use a disposable container and confirm Orchard opens the matching native ID before and after a Docker rename.
