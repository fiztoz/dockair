# DockAir Desktop and Orchard

DockAir Desktop is a SwiftUI companion built from this checkout, not an Orchard fork or a bundled installer. On macOS 26+ with a running DockAir gateway and the Docker CLI:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
dockair status
make desktop-app
open bin/DockAir.app
```

The local build uses an ad-hoc signature with Hardened Runtime, not a Developer ID signature. Move an existing output aside before rebuilding. For development without a bundle, run `xcrun swift run dockair-desktop`. For a separate distribution build see [Developer ID setup](RELEASING.md#configure-apple-signing). Neither target installs the app, starts the gateway, or requires Orchard.

By default this opens the local gateway at ~/.dockair/docker.sock. To select another gateway, set DOCKAIR_HOME to its absolute data directory. Set DOCKAIR_DOCKER to the absolute Docker CLI path if it is not in /opt/homebrew/bin or /usr/local/bin. The client supplies an explicit Unix host; changing Docker contexts or DOCKER_HOST does not retarget the app.

## Overview and menu bar (unreleased)

The window opens on **Overview**. Across all workspaces, the Containers sidebar distinguishes a pending check, unavailable inventory and a successful empty result. For error details and a manual retry, choose Overview. Search by name, image or any part of the container ID. The counts cover the whole inventory, not just search results. Stopped counts created and exited containers; paused, restarting and unrecognized states appear under Other. An unavailable inventory is not an empty one.

Select a row for details. Returning to Overview stops detail polling. Changing the selected container invalidates pending validation, even if you immediately return. An action already sent can still complete. If the selected container disappears, DockAir returns to Overview rather than following a same-name replacement. Use **⌘R** to refresh. The menu bar shows the last successful inventory count and check time, not a continuous health signal. Use **Refresh** for a new snapshot or **Open DockAir** to show the window. Quitting the app does not stop the gateway.

Select a DockAir container to see its state, full ID, CPU percentage (can exceed 100%), memory in MiB and the last 200 log lines, capped at 256 KiB of combined output. Standard output and error are collected separately, not chronologically merged. The app polls about two seconds after each refresh and keeps up to 90 samples for the current selection. It does not request unsupported log timestamps. Confirm Start or Stop only for the intended container. The app looks up its identity and state again before sending the action. It does not control Kubernetes nodes, isolated jobs, cloud VMs or unrelated Apple containers.

## View in Orchard

If you have a compatible [Orchard](https://github.com/andrew-waters/orchard) installed at /Applications/Orchard.app, select **View in Orchard**. The app looks for a single native container with the matching `io.dockair.id` label and opens [Orchard’s container URL](https://github.com/andrew-waters/orchard/blob/main/Orchard/Services/DeepLink.swift) in that specific application. A Docker rename does not necessarily change the native ID. Missing, ambiguous and unsafe identities are refused. The handoff sends only the native ID; it does not share the Docker socket, launch a service or configure Orchard. Use DockAir for changes so its ownership records stay consistent.

The desktop model, including logs, stats, stop/start and link resolution across a rename, was tested with a real private gateway. Launch and navigation in Orchard itself have not been verified. For a manual check, use a disposable container and confirm Orchard opens the matching native ID before and after a Docker rename.
