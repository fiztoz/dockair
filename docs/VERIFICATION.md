# Swift verification record

## Signing identity configuration (unreleased)

The release workflow test failed when it found the Application identity in the plain variables context. It now checks all seven Apple settings against their matching secret names, rejects `vars.APPLE_` references and checks that only the signing step uses secrets. This is an offline YAML check. It does not confirm log masking, key import or notarization on a hosted runner.

## Signing-input test deadline (unreleased)

The hosted macOS job in [run 53131517206](https://github.com/fiztoz/dockair/actions/runs/53131517206) reported empty stderr instead of “Unexpected signing input entry”. Bun also reported a 5,000 ms test timeout (5,018 ms elapsed). The same test had passed in 3,576 ms on the earlier hosted run. It started Python 13 times under one deadline: five ZIP fixtures and eight validator calls. The old nonzero-exit assertion did not distinguish a normal rejection from a terminated child.

Locally, the old test passed in 1,140 ms. In a temporary copy with 380 ms added before each Python invocation, Bun timed out and a validator child returned `SIGTERM`, no exit code and empty stderr. The hosted log does not identify the child signal or explain the timing variation. Each ZIP now has its own test and temporary directory. With the same artificial delay, all eight rejection cases exited 1, reported the expected reason and left no `bin` directory. The production validator and test timeouts are unchanged.

## CLI-only installer preflight (unreleased)

Building without `--app` and `--pod` skipped the branch that passed `--scripts` to `pkgbuild`. Tests ran the source preinstall script directly but did not check that the CLI package actually contained it. A regression in `scripts/tests/unified-installer.test.ts` built and expanded an unsigned CLI-only fixture and failed on the missing preinstall registration. Both package modes now attach a preinstall script. The CLI variant rejects an unmanaged command and a linked license destination without claiming Desktop or helper paths.

With development binaries, both unsigned package variants were expanded locally. Each of the three component scripts was registered and executable. Against temporary targets, each accepted a clean target and rejected links at its own destinations only (command, licenses, app and helpers; 15 cases in total). This did not exercise a system installation or a receipted upgrade.

## Desktop network removal (unreleased)

The [live resource pass](#desktop-live-resource-pass-unreleased) exposed a mismatch: a never-started container reserved a network but had no live endpoint. Desktop used the empty `Containers` map from inspect as proof that removal was safe. The gateway correctly refused the request. The old Desktop test scripted an empty endpoint map even after connection and assumed removal would succeed.

`desktopNetworkWithNoLiveEndpointsCanStillBeInUse` failed before the fix. Desktop now labels the count **Live endpoints** and requires an exact full ID from `network ls --no-trunc --filter id=ID --filter dangling=true --format '{{.ID}}'` before offering Remove. Reinspection after confirmation repeats the check. Scripted requests cover usage changes, malformed or missing replies, live endpoints and successful removal of an unused network. The real Docker CLI ran that query against a private gateway with a fixture runtime, not Apple Container. The check is not atomic with deletion; the gateway still makes the final decision.

A release build at `407b075` then ran against a private gateway with Apple Container 1.8.0. A never-started container reserved a disposable network. The CLI reported zero endpoints but listed the network as used. Desktop showed **Live endpoints: 0**, explained that created or stopped containers can reserve a network and did not offer Remove. After the private CLI removed that container, the unused filter returned the same full network ID. Refresh and reinspection exposed Remove, and the confirmation named that network and its full ID. Accessibility returned -25205 on confirmation. Without repeating the action, we verified that the network was gone from Desktop, the gateway and Apple Container. This pass did not race a new reservation against confirmation.

## Desktop live resource pass (unreleased)

A release build of the app drove a private gateway with disposable containers, volumes and networks. Controls were pressed through Accessibility, not a physical mouse or keyboard. Cancel and confirm buttons often returned Accessibility error -25205, so each result below was checked separately with the Docker CLI.

- **Containers:** Stop, Restart and Remove acted only on the chosen container. Cancelling Stop and Remove changed nothing. Restart kept the container ID and changed its start time.
- **Volumes:** one created in the app was removed after confirmation. One created with the CLI had no Remove button.
- **Networks:** one created in the app accepted a created container. A network with a running container had no Remove button. A network whose only member had never started showed 0 containers and did offer Remove; after confirmation the network was still there.
- **Images:** see [Familiar image names](#familiar-image-names-unreleased) for inspection and removal. In a separate pass at `ac0d2b9`, **Tag Selected** targeted a new, unused alias for the cached `alpine:3.22` image. Cancel left the image unchanged. Continue sent one tag request. Desktop showed both names, Docker resolved them to the same full image ID, and Apple Container showed the same digest for both. Removing only the temporary alias by name, without force, restored the original list of names and digests. Replacing an existing tag was not tested.

**Actions menu.** The container page's icon-only Actions menu was missing from the Accessibility tree, and background clicks at its position did not open it. SwiftPM stamps the app with SDK 26.0. A small probe app reproduced the problem on macOS 27.3.1 only with that stamp: icon-only menus were missing, while menus with a visible title were listed. Built with SDK 27.3, the same icon-only style was listed. The menu now shows its title. In the rebuilt app it was listed as a menu button, and Restart and Remove were run from it. There is no automated regression test: a hosted window that is never shown omitted even the Start button from its tree. VoiceOver itself was not tested.

The test containers, networks and volumes were deleted afterward. Apple's image list matched the one saved before the pull.

## Container status text (unreleased)

The live Desktop pass showed only “Up” and “Exited” because the gateway omitted the duration and exit code that Docker includes. `containerStatusReportsDurationAndExitCodeLikeMoby()` failed before the change. Companion tests cover the go-units duration boundaries, an unobserved exit and a saved exit from an earlier run. On a private gateway, the real Docker CLI then listed a container whose `sleep 3000` had finished as `Exited (0) 4 minutes ago`, and as `Up 4 seconds` after a restart. Restarting status, health suffixes and LinuxPod members were checked with fixtures only.

## Familiar image names (unreleased)

In a live Desktop pass against a private gateway, `hello-world:latest` appeared in Images but would not open: “The resource changed.” Docker's image list shows the familiar name, while DockAir's inspect response said `docker.io/library/hello-world:latest`, so the Desktop identity check refused it. Direct gateway queries showed the same mismatch for `alpine:3.22` and `prom/prometheus:latest`, but not for an `mcr.microsoft.com` image. Every Docker Hub image was affected. The Desktop fixtures had used matching names and could not show it.

Moby 26.1.0 reports familiar names, so the gateway was corrected and the Desktop check left strict. `imageReferencesSplitTagsFromDigestsLikeDocker()` failed before the change. Tests that had expected full names, including the real Docker CLI fixtures for list, inspect and prune, now expect familiar ones. With the rebuilt gateway, the same screen opened the image, named its tag and full ID in the removal warning, and removed it. Apple's image list then matched the list saved before the pull. No other image was changed.

## Desktop safety review (unreleased)

Offline fixtures reproduced three gaps: an invalid digest collection compared equal to an empty one during removal, leaving and returning to a selection allowed a delayed stop, and preflight accepted a linked license destination. The updated tests require inspection without deletion, rejection of malformed network labels, invalidation of the delayed action, and refusal of the link. A paused Compose batch also verified that a manual refresh did not interleave and no second mutation followed a selection change. Kubernetes model tests cover namespace removal, reappearance without automatic selection, and the verified Pod namespace. These tests did not drive live mutations or the GUI.

Rebuilt the ad-hoc app, assembled a local unsigned development installer with the existing CLI and helper binaries, and verified its expanded payload and archive smoke test without a system installation. The installer checks are not atomic with subsequent filesystem changes. No Apple signing credentials were used.

## Desktop keyboard checklist (unreleased)

**Typed filtering.** In the isolated release build, the driver sent keyboard events directly to the search fields, not Accessibility value writes. Typing `redis` in Overview left only the cache result in the detail list and both containers in the sidebar. Typing `absent` produced “No Results” in Compose, Networks, Images and Volumes. After Escape, the respective listings were visible again. The temporary fixture recorded only inventory reads and never used a real Docker socket. The Bun tests below cover the equivalent read-only fixture, not SwiftUI keyboard delivery.

**⌘F focus fix.** The first version of Edit → Find… published the search field through `focusedSceneValue` and disabled itself when that value was missing. On Volumes, ⌘F followed by a letter typed into New volume name. A temporary in-app probe reproduced this in a visible, active, key window while that field was being edited: AppKit matched ⌘F twice, but the menu item was disabled and its action never ran. Why SwiftUI withheld the value was not established. Find now signals the visible search field through an object shared by the one main window. With the same probe, two ⌘F lookups and one direct menu action each ran the command and moved focus from the name field to Search. In a clean build without the probe, foreground Tab, ⌘F, `z` put `z` in Search and left the name empty; with `q` already typed in the name field, ⌘F, `y` put `y` in Search and left `q` unchanged. Only inventory reads reached the fixture. A later run of the same build sent foreground ⌘F on the other four screens. On Overview, with the sidebar row selected, typing `red` left only the cache result. On Compose, `q` went into Search. On Images and Networks, `a` was typed into the pull or name field first; after ⌘F, `q` went into Search and `a` was unchanged. `desktopFindFocusesSearchOnlyWhenAvailable` hosts the search modifier in a window that is never shown and checks that a Find request focuses the search field, and does not while a confirmation is pending. It failed with the focus change removed and with the availability check removed. It does not cover the menu item or ⌘F delivery. `desktopFindWaitsForContainerFailureAlert` hosts Overview and Compose and checks that Find leaves focus alone while “Container action failed” is pending, then works once it is dismissed. Both cases failed before that check was added. Images, Volumes and Networks use the same condition but are not hosted by the test.

**Window lifecycle.** The window's close button stopped inventory polling while the app kept running. Launching the running app again restored one main window in the same process, and polling resumed. **Open DockAir** in the menu-bar extra worked when chosen by hand. ⌘W closed the window when pressed by hand. One earlier synthetic ⌘W had not, which was a limit of that automated run.

**Menu-bar registration.** In the `ac0d2b9` pass, the disposable app’s icon was missing. Its launcher set the test paths and replaced itself with DockAir using `exec`. In a sample from that run, `MenuBarAgent` reported 59 PID-version mismatches and AppKit logged 59 status-item activation failures. The main window still worked, so inventory polling alone did not reveal the failure.

A release build at `79ff032` reproduced the failures on macOS 27.3.1. With the same test bundle ID, private read-only fixture and DockAir machine code, a launcher that did nothing but `exec` DockAir produced 52 mismatches and 52 activation failures in 53 seconds. Direct launches before and after that control each created one status-item scene with no activation failures. Only `CFBundleExecutable` differed between the control and direct plists. For disposable app bundles, launch DockAir directly and supply private paths through the test copy’s `LSEnvironment`, not a wrapper. The shipped bundle already launches DockAir directly. The packaging test checks the executable name and absence of `LSEnvironment`.

**Menu-bar Refresh.** Successful registration does not prove the icon was visible. The menu-bar window capture was blank and Accessibility did not identify the item. Live Refresh remains unverified: polling stopped with the window closed, but requests after reopening could not be attributed to Refresh.

`desktopMenuRefreshUpdatesIdleInventory` hosts the real `InventoryMenu` in `NSHostingMenu` with a fake inventory, no window and no polling. Invoking Refresh sent exactly one additional `ps` request, advanced the check time and changed the menu from “0 of 0 running” to “1 of 1 running”. This passed in 20 fresh test processes. It tests action dispatch and the updated snapshot, not whether macOS displays the icon.

For a manual pass on an available Mac, use an interactive shell in the checkout with Bun on PATH. This launches a development executable, not the installed app. Quit other development copies first. The private directory must be new and empty. Do not point this at a real profile or gateway.

```sh
(
  set -eu
  umask 077
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  command -v bun >/dev/null
  xcrun swift build -c release --disable-automatic-resolution --product dockair-desktop
  tmp=$(mktemp -d)
  tmp=$(cd "$tmp" && pwd -P)
  printf 'Private fixture directory: %s\n' "$tmp"
  mkdir "$tmp/data"
  /usr/bin/install -m 700 scripts/tests/fixtures/desktop-inventory.ts "$tmp/fixture.ts"
  export DOCKAIR_HOME="$tmp/data" DOCKAIR_DOCKER="$tmp/fixture.ts" DOCKAIR_CONTAINER=/usr/bin/false
  "$DOCKAIR_DOCKER" --host "unix://$DOCKAIR_HOME/docker.sock" ps --all --no-trunc --format json
  test -x "$DOCKAIR_DOCKER" && test -d "$DOCKAIR_HOME" || exit 1
  test ! -e "$DOCKAIR_HOME/docker.sock" || exit 1
  .build/release/dockair-desktop
)
```

1. Verify only `store-web-1` and `store-cache-1` appear. Click Overview in the sidebar. Press ⌘F and **type** `redis` without clicking the field. Expect only the cache result in the detail list; the sidebar and total count should still show both. Clear the field and check both results return. Repeat with Edit → Find…. Do not substitute an Accessibility value write for typing.
2. Open Compose and search for `store`, then a nonexistent project. Clear the filter. On Networks search for `store-network`, then check ⌘R without changing workspaces. In Images and Volumes, distinguish search from the create/pull field: typing after ⌘F must not edit a resource name.
3. Open the running web detail. Check its log marker and that ⌘F does nothing there. Open the shell confirmation and press Escape. Verify the same detail is visible with no active session. On Compose, dismiss a confirmation with Escape without applying changes. The fixture never runs a command or connects to a socket.
4. Close the window with ⌘W, not the app. Verify the menu-bar snapshot says one of two running. Note the check time and wait several seconds with the window closed. Verify the time is unchanged, choose **Refresh**, then open the menu again and verify a later check time **before** reopening the window. Choose **Open DockAir**, check there is just one main window, and quit the test copy. Remove only the temporary fixture directory from this run after quitting. This exercise cannot verify live mutation or populated Kubernetes views; see the Kubernetes GUI pass below.

## Desktop sidebar and Accessibility (unreleased)

A temporary ad-hoc test app ran the Desktop executable with a private data directory and a read-only Docker CLI fixture. macOS Accessibility exposed the running and exited rows, the selected container's log marker, an Open Shell confirmation sheet and the Networks inventory. The Cancel action reported an Accessibility error; the sheet disappeared but the navigation sequence was ambiguous. No shell or mutation request reached the fixture. This was not a visual layout check or a live gateway test.

During an inventory failure on Networks, the sidebar cleared its rows with no indication that the list was unavailable. The sidebar now distinguishes initial loading, failed refresh and empty success. The rebuilt app exposed “Inventory unavailable” and then “No containers” in both Overview and the sidebar, and restored both rows when the fixture recovered. See `desktopSidebarSeparatesOutagesFromEmptyInventoryAndRecovers()`. A subsequent window-only pass visually checked Overview, CPU and memory charts, logs, Compose grouping and health, and the Kubernetes empty state in a private directory. With short fixture hashes, Compose originally showed only a generic label warning. The rebuilt app showed “Read-only: Missing or invalid configuration hash” and opened the selected web replica's expected log marker. The same guard controls action planning and the displayed explanation. Tests cover malformed and conflicting hashes, duplicate replica numbers and path mismatches.

Cancel again returned an Accessibility error; the sheet disappeared without a shell request. Setting the search field's Accessibility value changed the displayed text but did not filter the list. Neither result establishes normal keyboard behavior. Verify typed search, cancellation and menu-bar reopening separately. No managing actions or populated Kubernetes screens were exercised in this pass.

**Earlier parallel run.** After correcting test formatting, the offline check passed Desktop (36 reported), Cloud (12), Node (183) and Bun (68), but failed Core at `ReadChunkTests.swift:68`, `EnginePodHealthTests.swift:72` and `BuildKitTests.swift:88–89`. The BuildKit fixture reported socket timeouts. The same three tests passed together in 0.869 s without changing deadlines. This does not explain or supersede the full-suite failure. Python passed separately (59).

## Offline scheduling and DNS rollback (unreleased)

A separate 24-test Swift 6.4.4 probe measured 24 overlapping bodies with `-j 8`, eight with maximum parallelization width eight, and one with `--no-parallel`. Start messages alone do not measure overlap: even the bounded probe printed 24 starts before the first completion. Local Make targets now request width eight where available and otherwise serialize tests, preserving explicit CI flags. A deterministic health test checks failure accounting just before, at and just after the ten-second startup boundary. No existing timeouts changed.

The first bounded run passed the three earlier failures but reported EADDRINUSE in `hostDNSUnwindsTCPWhenUDPPortIsOccupied`. An independent loopback probe demonstrated that reserving UDP first allowed another listener to own TCP on the same port. Both the initial TCP bind and the subsequent rebind could then fail without exercising UDP rollback. The saved run does not identify the owner. The revised test reserves UDP after the actual TCP listener has bound, checks EADDRINUSE and the original channels' states, and still requires a fresh TCP bind. Both focused loopback tests passed.

The final bounded offline check passed (36 Desktop, 1,243 Core, 12 Cloud Swift tests reported including skipped opt-ins, 183 Node and 70 Bun); Python passed separately (59). This is evidence for the bounded configuration, not a diagnosis of each previous timing failure or a claim of reliability at unrestricted width.

## Unified installer (unreleased)

**Hosted lifecycle verification.** [Unsigned preview 53212603292](https://github.com/fiztoz/dockair/actions/runs/53212603292) passed on attempt 1 at `f6e82e5`. The [macOS 26.7.3 job](https://github.com/fiztoz/dockair/actions/runs/53212603292/job/164800818322) downloaded artifact `18432327170` and verified the assets. Both DockAir receipts and all four destinations were initially absent. For the unmanaged app and linked CLI, Installer exited 1 and the verifier found each exact refusal in fresh `install.log` entries, not in the captured command output. The fixtures survived the refusals and no DockAir package was left installed.

The default install verified Desktop and the CLI without helpers. Reinstalling with helpers verified both receipts, 13 distinct checksums including `PodSupervisor`, and supervisor executability. After verifying the installed files against the payloads and receipts, the job removed the files and forgot the receipts. It then installed the checksum-pinned published v0.25.0 CLI package and upgraded it in place to the branch's `0.26.0` Desktop and CLI build before removing that installation. Both removals left the checked destinations and receipts absent and preserved the test marker in `~/.dockair`. This was not the published v0.26.0 → v0.27.0 upgrade, a migration of real user data or an app launch. Signing and draft creation were skipped.

The separate [PR checks](https://github.com/fiztoz/dockair/actions/runs/53212585880) at the same revision passed on Linux. GitHub could not assign the macOS job a runner on either attempt (runner ID 0, zero steps). The preview's successful macOS build and tests do not change the PR check result.

**Conflict verification.** [Preview 53181919157](https://github.com/fiztoz/dockair/actions/runs/53181919157/job/164706284041) at `ab0c69c` passed packaging and download verification. On macOS 26.7.3, Installer exited 1 for the unmanaged app but neither captured stream contained the expected refusal. The verifier stopped before the linked CLI or installation tests. The job did not retain the script output, so its exact failure cause is unknown.

The source preinstall script returned 1 and the expected messages for both conflicts on a temporary target. A simulated refusal recorded only in newly appended Installer log lines reproduced the hosted verifier error. The verifier now checks those lines when the direct output lacks the refusal. Offline tests require the correct path and exit code and reject prior messages, changed log identity, an observed size decrease, a linked or oversized log and unrelated failures. These checks do not establish what the failed runner logged.

**Extended workflow fixtures.** The workflow regression failed against the old job because it lacked the lifecycle step. The new Bun tests simulate Installer, receipts and privileged commands in temporary directories. They check the order of conflict refusals, default install, helper reinstall, removal, older install and in-place upgrade. Negative cases include unrelated Installer failures, stale receipts, changed files and a modified user marker. No system commands are executed by the simulation.

Compared saved v0.25.0 and v0.26.0 unsigned installers against their public GitHub asset SHA-256 values. Both expanded to CLI-only packages with 102 files each. In the earlier local unified package at `f8f519f`, all 109 main and 14 helper files were listed in their respective component bills of materials. This is package inspection, not receipt evidence.

**Earlier hosted installation.** [Unsigned preview 53156982967](https://github.com/fiztoz/dockair/actions/runs/53156982967) passed on the first attempt at `097215f` on `feature/desktop-app`. It used the checkout's `0.26.0` version, not the published v0.26.0 package. The [macOS 26.7.3 job](https://github.com/fiztoz/dockair/actions/runs/53156982967/job/164626706084) verified the downloaded assets and exercised the per-user archive in a temporary prefix, including helper opt-in and uninstall.

On the same disposable runner, macOS Installer installed Desktop and the CLI. The app, CLI and main receipt reported `0.26.0`, and the helper directory was absent. Reinstalling the same package with helpers selected passed the helper receipt and Desktop checks. All 13 helper checksums matched and `PodSupervisor` was executable. Installer described both operations as upgrades. The job did not check for a prior receipt before the first install or install an older version first, so it proves neither a clean baseline nor a cross-version upgrade. It did not uninstall the system package, launch Desktop or run the helpers. Signing and draft creation were skipped.

**Local package inspection.** Built an unsigned local development package using the unchanged 0.26.0 source version, not the hosted release. Installer choice inspection showed mandatory Desktop and CLI, with LinuxPod helpers selectable and initially off. Full expansion verified the two receipt identifiers, scripts, versions, ARM64 app signature, helper manifest and byte equality with archive CLI and helpers. The signing handoff round-tripped the Desktop executable too. Temporary targets exercised clean and conflicting preinstall paths. No system installation, hosted upgrade, Developer ID signing, notarization or GUI launch was performed.

**Permissions regression.** A private build umask and metadata-preserving copies put a root-owned 0700 app and 0600 metadata in the first bill of materials. Signature checks alone missed that ordinary users would lack access. The new verifier rejected a private dependency license in that package. Staging now normalizes modes without modifying the sources. The rebuilt package passed; the bill of materials showed 0755 for the app directory and executable and 0644 for Info.plist. The negative fixture uses a compiled arm64 stub because the local system true executable has arm64e instead of arm64.

## Signing job isolation (unreleased)

Offline release tests check the protected-tag gate, separate runner, credential scope, verifier and draft dependencies, preview retry constraints and malformed input rejection. A local handoff using existing 0.26.0 binaries returned byte-identical CLI and pod files. In a new staging directory without Swift checkouts, the staged notices produced an unsigned installer and archive, both verified against the CLI. This did not test GitHub environment approvals, hosted jobs, actual credential import, Developer ID signing, notarization or Desktop distribution.

## Desktop Kubernetes (unreleased)

The first native dashboard probe failed parsing a Pod after 45.693 s. Validation incorrectly imposed the 63-byte container label limit on each Pod name component. A 72-byte controller-manager mirror Pod fixture reproduced the failure. The corrected parser validates the subdomain syntax and 253-byte total length while retaining the 63-byte namespace and container checks. The fresh native probe passed in 35.751 s, including a real long mirror Pod name, all seven resource lists, read-only doctor and a bounded CoreDNS log snapshot. PV and PVC lists were empty. No matching native clusters or nodes remained.

Run only `FILTER=nativeKubernetesDashboard` with the existing native Kubernetes settings and `DOCKAIR_TEST_K8S_DASHBOARD=1`. This uses one disposable control plane. Fixtures exercise namespace and UID validation, a replacement Pod during log collection and same-name cluster replacement before repair. The native run did not test live repair or interactive SwiftUI controls. The GUI pass below did.

A manual GUI pass then drove a release build of the Kubernetes screen at `fa91244` against one disposable single-node cluster with a private data directory. Docker inventory came from the read-only fixture. Controls were pressed through Accessibility, not a physical mouse or keyboard.

- The screen required an explicit cluster choice, then showed the Ready node. Diagnose reported the API server and DNS ready.
- Pods showed “No resources found” in `default` and all eight Running Pods in `kube-system`. The CoreDNS log sheet had the right Pod in its title and closed with Done.
- After the selected namespace was deleted with `kubectl`, Refresh asked for an existing namespace instead of picking another.
- After a forced guest power-off, Refresh showed the control plane as not running. Cancelling Repair left the cluster stopped. Confirming it restarted the same cluster, and the screen then reported the API server and DNS ready.

Cancel and Repair in the confirmation both returned Accessibility error -25205. The cluster state above, checked separately with the CLI, is the evidence for each result. The pass did not cover a worker node, isolated jobs, named disks, other resource kinds or Repair on a damaged but running cluster. The cluster was deleted afterward.

**Two-node dashboard data.** At `a0ec6e6`, a disposable cluster with one worker was created in 43 seconds. A direct-launch test app reached the Kubernetes cluster picker, but the automation session expired before cluster selection. This pass did not verify the two-node SwiftUI lists or Repair.

A temporary, individually filtered Swift test called the dashboard reader on that cluster and passed in 1.563 seconds. Both v1.35.5 nodes were Ready. Read-only Diagnose reported the API server ready. The reader returned five namespaces, no Pods in the test namespace and ten running system Pods, two on the worker. It also returned a bounded CoreDNS log snapshot, a zero-replica Deployment (0/0 ready), a ClusterIP Service (8088/TCP), a Bound 64Mi persistent volume and its Bound claim. The volume used a placeholder CSI driver; no Pod mounted it and no storage I/O was tested.

Checks with an explicit private kubeconfig confirmed the nodes and fixture objects. After deletion through the private store, neither VM ID resolved, the cluster record and kubeconfig were gone, and the native container, image and volume inventories matched their baselines.

## Desktop Compose (unreleased)

With a cached Python image and Docker Compose 5.8.1, `nativeDesktopCompose` passed in 57.791 s. The test used a private gateway, fresh CLI configuration, pulls disabled and two network-disabled services. After removal of its temporary YAML file it discovered both services, read replica logs, restarted one service, stopped, started and stopped both, then removed the exited containers. The store was empty and no matching native containers or temporary directories remained. Run separately with `DOCKAIR_DEFAULT_NETWORK_ANCHOR=0 DOCKAIR_TEST_DESKTOP_COMPOSE=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container make test-native FILTER=nativeDesktopCompose`. Offline fixtures cover health, one-offs, stale labels, conflicting origins, replacement during a batch and lost replies. This verifies the model, not GUI interaction.

## Desktop console (unreleased)

The isolated nativeDesktopFleet test passed in 16.979 s with a private gateway, cached Python image, pulls disabled and no guest networking. The follower saw the initial marker and a second line triggered after subscription. Guest shell arithmetic produced guest-42 only after both stdin and stdout tested as terminals. The CLI returned exit 17. The test also exercised rename, stop, start and removal. This covers the model, not interactive SwiftUI controls, terminal emulation or process-tree cleanup.

## Desktop management (unreleased)

Offline request fixtures exercise restart and non-force removal, allowlisted container inspection, tag changes, volume markers and concurrent replacement, and network/created-container checks. A real Docker CLI against a temporary scripted Unix socket returned the expected list fields (71-character image ID, volume name, 64-character network ID). This is not evidence of live resource mutation or SwiftUI interaction.

## Desktop overview (unreleased)

The first selection regression reproduced automatic log reads on launch and after a same-name replacement. Offline model tests now cover explicit selection, replacement, empty versus failed inventory, stale refresh ordering, mixed states and search. The window and menu have compiled but have not been exercised interactively. The earlier native result predates this change.

Two parallel checks failed at the post-close connection probe in `kubernetesIsolatedForwardPinsOriginalJob`, after 4.332 s and 12.879 s. The earlier independent and instrumented passes observed no failure. A separate loopback control demonstrated that either a duplicate descriptor or a new listener bound to the same port can accept a connection after the original descriptor closes. Neither explains the historical failures conclusively. The test still fails on any successful connection and still requires zero guest execs; it now records both loopback ports on unexpected success. The instrumented full check passed (forwarding test 23.609 s). No production forwarding behavior or deadline changed.

## Desktop app packaging (unreleased)

The positive bundle test failed before the builder existed. Four macOS Bun tests then passed: packaging and strict signature validation, invalid version, missing Developer ID configuration and existing output. The actual SwiftUI release build produced an ARM64 `bin/DockAir.app` with identifier `io.dockair.desktop`, version 0.26.0, Hardened Runtime and an ad-hoc signature. No GUI launch, Developer ID signature, notarization or Gatekeeper acceptance was tested.

## Isolated VM identity at startup

The pre-start check inspected the VM before reading the Pod. A replacement during that GET could reach name-based bootstrap and the Running status patch before cleanup detected the ownership change. Earlier fixtures replaced the Pod or the VM at other stages. In `kubernetesIsolatedRechecksVMBeforeBootstrap`, changing the native owner during that GET reproduced both an unexpected start and a status update. The runner now rechecks the stopped VM, cluster, command and mounts after the Pod read and runner lock, and verifies creation date and label again after bootstrap before starting init. The regression passed with no start, patch or removal. All 21 isolated fixtures passed; `nativeKubernetesIsolatedPod` passed in 55.2 seconds. External changes can still race name-based Apple operations. Never race another native client or delete a VM or disk whose creation time could not be confirmed.

## Installer-only preview recovery (0.25.0)

Read-only replay of attempts [one](https://github.com/fiztoz/dockair/actions/runs/52264819926/attempts/1) and [two](https://github.com/fiztoz/dockair/actions/runs/52264819926/attempts/2) of the 0.24.0 manual preview selected the same attempt-one upload despite different package job IDs. Both verifier jobs had zero steps and no assigned runner. The final successful preview is not eligible. No live rerun was requested during this check.

Offline tests in `scripts/tests/release-runner.test.ts` cover both carried and newly built packages, allocation-only failures, missing or changed artifacts, stale confirmation, and lost POST responses. The fake API records the target job and rejects unintended calls. These tests do not provision runners or verify GitHub capacity.

## Native container resource report (0.25.0)

`ResourceReportTests.swift` distinguishes zero from unknown, checks ownership and simulates VM replacement while a disk measurement is pending. `nativeDockerContainerSize` used the checkout CLI, a private gateway and one cached, network-disabled Alpine VM. The table and JSON reported the running VM, with positive guest usage, limit and bundle size. After exit both memory fields were null. The stopped bundle measurement matched Apple’s disk usage, Docker inspect and the container list and disk usage API. The test removed the VM.

## Kubernetes diagnostics (0.25.0)

Returning native status alone missed an unavailable API, absent or stale DNS Pods and a stale worker proxy in fixtures. `kubernetesDoctorChecksWithoutMutationsAndRepairsOnlyOnRequest` checks read-only operation, single-node start and proxy repair, and refusal to operate on a replacement VM. The worker fixture checks the failing proxy stage.

`nativeKubernetesDedicatedWorker` passed in 149.9 seconds on a disposable two-node cluster. After a forced guest shutdown, `doctor` exited nonzero and the cluster remained degraded. `doctor --repair` recovered the worker. Its boot ID changed while the control plane’s did not. A new Pod reached the Service by name on its first attempt, and a fresh diagnostic passed. This was a guest shutdown, not a host reboot.

## Isolated jobs across a two-node outage (0.26.0)

`nativeKubernetesIsolatedRecovery` passed in 98.5 seconds on a private two-node Apple Container cluster. An offline Python VM appended a unique marker and boot ID to a named disk, synced it, and served a loopback connection. After forced guest shutdown of the worker, the existing connection exchanged data and a new attached command read the writer's boot ID. The log follower and original attached command were still running.

After shutdown of the control plane, the runner, follower, exec and relay exited, the client disconnected and the listener closed. The relay exit 137 and failed node-side Pod GET occurred during this interruption. The VM was absent, but the original Pod UID and job nonce remained recorded. Disk deletion was refused. Interrupting `start` between node boots returned 130. A fresh `doctor --repair` completed recovery with new boot IDs for both nodes and retained the receipt. Two cleanup calls left the original Pod Failed/Interrupted. A different VM read exactly one marker and writer boot ID before explicit disk deletion. No test cluster, job VM or disk remained. This tests forced guest shutdown, not a Mac reboot, Apple service restart or unsynced write durability.

The offline `kubernetesIsolatedVolumeSurvivesInterruptedCleanup` fixture covers a different outcome: exit 17 was known before an injected terminal status failure. Cleanup from a fresh client preserved ExitCode17 and the disk, without starting or removing the VM twice.

With real `DOCKAIR_TEST_RUNTIME` and `DOCKAIR_TEST_KUBECTL` paths and the cached `docker.io/library/python:3.12-alpine` image, run `DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_K8S_JOB_RECOVERY=1 make test-native FILTER=nativeKubernetesIsolatedRecovery`.

## Local LoadBalancer (0.26.0)

`KubernetesForwardTests` passed 18 tests. The new two-port test failed against the unsupported stub. It then exposed a premature NIO `isActive` check that blocked both clients before child initialization completed. Removing that check restored binary half-close exchanges. The existing refusal test counted two callbacks instead of one with a new optional closure parameter; keeping the original overload restored its callback behavior. Additional fixtures cover same-name UID replacement before a connection, idle spec changes, fixed and ephemeral ports, unsupported configurations, rollback on a busy second port, cancellation and deletion.

`nativeKubernetesLoadBalancer` passed in 50.6 seconds and, with the final admission checks, 53.8 seconds. On separate disposable Apple Container clusters, the checkout CLI opened two ephemeral loopback ports for a two-replica BusyBox Deployment's LoadBalancer Service (ports 80 and 8081). HTTP requests through both returned web Pod hostnames. Service UID, spec and status remained unchanged. Service deletion produced the expected nonzero exit and both ports refused connections. No test cluster remained. This verifies reachability, not a distribution ratio or a provisioned external IP.

With real `DOCKAIR_TEST_RUNTIME` and `DOCKAIR_TEST_KUBECTL` paths, run `DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_K8S_BALANCER=1 make test-native FILTER=nativeKubernetesLoadBalancer`.

## Isolated Pod scheduling and runtime selection (0.26.0)

Before the fix, `kubernetesIsolatedRejectsUnsafeCreatedPod` returned the fixture VM's exit code 17 when admission injected a runtime class. The verifier checked the scheduler and gate but not `runtimeClassName`. With the check in place, all three create-response mutations (class injection, scheduler replacement, gate removal) fail before a Pod GET, job receipt or VM creation.

`nativeKubernetesScheduling` passed in 43.7 seconds on a disposable single-node Apple Container 1.8.0 cluster. A server dry-run rejected a missing RuntimeClass. Creating the class with a unique handler absent from the node's advertised list allowed two synthetic Pods through admission. Both used a nonexistent image with pull policy Never. The default scheduler reported SchedulingGated. After UID-conditional gate removal on both Pods, the default scheduler bound its Pod, but a FailedCreatePodSandBox event for that UID named the unavailable runtime. The Pod requesting `dockair-isolated` remained unbound through that observation. Neither Pod had a container ID. This is not proof against manual binding or a test of a working VM handler.

With the stricter verifier, `nativeKubernetesIsolatedPod` passed in 53.9 seconds on a separate private cluster. No test cluster, job VM or job disk remained afterward.

To reproduce the scheduling probe, set `DOCKAIR_TEST_RUNTIME` and `DOCKAIR_TEST_KUBECTL` to the real executables and run `DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_K8S_SCHEDULING=1 make test-native FILTER=nativeKubernetesScheduling`. The test creates a temporary RuntimeClass only in its own cluster. It never removes a real job's gate.

## Isolated job volumes (0.26.0)

On Apple Container 1.8.0, `nativeKubernetesIsolatedPod` passed in 54.0 seconds with a private cluster and the checkout CLI. One offline VM wrote a unique marker at `/data/value` and ran `sync`. After job cleanup, cluster deletion was refused. A second VM with a different boot ID read the marker from the same disk. Explicit deletion removed the disk, confirmed with native volume inspection. No test VMs or job disks remained. This verifies normal job turnover, not recovery of unsynced writes or Kubernetes PVC support.

Fixture tests reject invalid names, missing disks, changed labels, timestamps and sources, wrong mount destinations and deletion during a job. A lost create reply cannot authorize adoption. A lost delete reply followed by confirmed absence clears the receipt without another native delete.

## Isolated job TCP forwarding (0.26.0)

The initial native test timed out reading a six-byte reply through the shared socket. Two probes received the correct bytes but no EOF, both with an immediate client half-close and after reading the guest greeting first. Instrumentation showed SHUT_RDWR returning ENOTCONN (57) with a valid descriptor. SHUT_WR returned success and both clients received EOF in about 0.35 seconds.

After removing instrumentation, `nativeKubernetesIsolatedPod` passed in 51.4 seconds on a fresh cluster. Two sequential clients half-closed after 5 and 131,072 binary bytes and received the greeting and reversed payload. A third connection received a greeting before sending data. Interrupting the forward closed that client and listener while the job stayed Running. The VM listed only `lo`. No test VMs remained. Offline tests reject malformed mappings and a changed job receipt before exec registration. This is not CNI or Kubernetes API forwarding.

## Isolated job exec (0.26.0)

The abandoned-runner regression restored a Running Pod and matching VM, then held only the ordinary cleanup lease. The first implementation incorrectly returned guest exit 23. With a runner-only lock, the fixture rejects exec before process registration. Other tests cover replacement between registration and start, lost start replies, cancellation and malformed commands.

The first native harness reached its 245-second deadline without useful stage output; the cause remains unknown. An instrumented run passed in 52.9 seconds. After removing the instrumentation and separating the runner lock, `nativeKubernetesIsolatedPod` passed in 52.8 seconds on a disposable cluster with the checkout CLI. Exec and init reported the same VM boot ID. Piped stdin, separate output/error and exit 23 worked. Interrupting the session returned 130, the guest process disappeared and a subsequent exec succeeded while the original Pod was still Running. After cleanup another exec failed. No test VMs remained.

## Isolated job logs (0.26.0)

`nativeKubernetesIsolatedPod` passed in 69.3 seconds with the checkout CLI and a private kubeconfig on Apple Container 1.8.0. A separate reader saw both output streams, tailed one line and followed new output with `--tail 0 -f`. Interrupting the reader returned 130 without releasing the job lease. After job interruption and cleanup, the CLI refused another read. No isolated job VMs remained. Offline fixtures cover binary output, a changed Pod image, VM replacement during open, and EOF after cleanup. This does not test the Kubernetes logs API.

## Isolated job cleanup after status failures (0.25.0)

Before the fix, a failed terminal status patch after VM removal caused a new client's `isolated-clean` to report `Failed/Interrupted` for both exit 0 and exit 17. The fixture now verifies `Succeeded/ExitCode0` and `Failed/ExitCode17` after recovery, no second launch or removal, and no duplicate patch when the API applied the update but lost the reply. A separate removal failure test verifies the result survives ownership checks against replacement VMs.

`nativeKubernetesIsolatedPod` passed on a disposable cluster in 69.6 seconds with the checkout's CLI and a private kubeconfig. The original Pods reported `ExitCode0`, `ExitCode17` and `Interrupted` respectively. No isolated VM remained. Status-update failures were injected only in the fixture.

## Interrupted waits with a preserved start time (0.25.0)

With inventory unavailable and a failed wait, restoring a stopped snapshot with its original start time left both `always` and `unless-stopped` idle before the fix. The eight existing lost-date cases passed in the same run. After the fix, `interruptedDatedStopRecoversOnce` checks all four policies, repeated reconciliation, and policy updates that must not start an already stopped workload.

`nativeInterruptedDatedStop` uses a private gateway, an already cached `docker.io/library/python:3.12-alpine` and a network-disabled VM. The test substitutes a failing wait, stops only the disposable VM via Apple Container, and confirms that the native start time was retained. Docker inspect reported `0 restarting -1` (count, state, exit code), then `1 running` (count, state). The test removed the VM. This exercises the recovery path, not actual Mac sleep, reboot or a shared service outage.

## Gateway startup (0.25.0)

A private fixture gateway returned 200 for `/_ping` while runtime health failed. The old CLI reported success. The updated CLI failed, then recognized the same gateway after health recovered. A separate Unix listener accepted and dropped the status request: this previously reached runtime preflight, but now stops with a status error. Missing and refused sockets still reach preflight.

`runtimeStartup` tests cover simulated interruptions, capped delays, cancellation, version and non-interruption failures. The opt-in `nativeRuntimeStartupAfterUnavailableXPC` first contacted a nonexistent service and then obtained real Apple health on the next attempt. This verifies error classification, not an actual Apple service restart, sleep/wake or reboot.

With Apple Container already running, both `serve --wait-for-runtime` and background `start` passed a live smoke test using a private store, socket and Docker configuration with the default network anchor disabled. In each case `status` reported ready, a second `start` recognized the gateway, `docker version` reported Engine 26.1.0/API 1.45, and `stop` removed the private socket.

## Phase 5 verification for 0.24.0

- **Kubernetes:** Apple Container 1.8.0's stock worker did not expose /dev/kvm. Two disposable Apple guests with and without the virtualization option also lacked the device on this setup. This is not a claim about all guest kernels. The [host-run prototype](KUBERNETES.md#run-an-offline-job-in-a-separate-vm) passed five offline tests and nativeKubernetesIsolatedPod (49.512 s, then 48.402 s with the native attachment and command checks enabled). The job boot ID differed from the node’s, only loopback was allowed, and the Pod stayed unbound. Checked success, exit 17, active-lease rejection, interrupt and cleanup. The initial status patch failed: both kubectl clients rejected escaped JSON slashes during YAML parsing. Server dry-runs isolated the difference. Encoding unescaped paths let isolated-clean recover the original Pod as Failed/Interrupted and the test cluster was deleted.
- **[Desktop](DESKTOP.md):** nativeDesktopFleet passed in 15.092 s with a private socket and disposable offline VM. The first run caught the gateway's 501 for log timestamps. The corrected request returned the marker. Verified live stats, rename, stable Orchard URL, stop, restart and removal. Orchard was not installed; no window navigation was tested.
- **[Cloud](CLOUD.md):** the first Linux compile exposed an Objective-C-only equality call in configuration checking. After switching to sorted JSON, Swift 6.2.4 on aarch64 Linux built the client and passed 12 scripted socket tests offline. The thirteenth test, nativeCloudHypervisor, compiled but was skipped: no KVM device. No real Linux VMM boot or cloud-provider run is claimed.

Run the native macOS checks separately with the Apple service running and a real kubectl. These use private state and may pull images:

~~~sh
export DOCKAIR_DEFAULT_NETWORK_ANCHOR=0 DOCKAIR_TEST_RUNTIME="$(command -v container)"
DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_K8S_ISOLATED=1 DOCKAIR_TEST_KUBECTL="$(command -v kubectl)" make test-native FILTER=nativeKubernetesIsolatedPod
DOCKAIR_TEST_DESKTOP=1 make test-native FILTER=nativeDesktopFleet
~~~

## Unflushed node files after a power loss

December 27, 2026 (UTC), macOS 27.3.1, Apple Container 1.8.0, Kubernetes v1.35.5. The routine native tests use `systemctl poweroff --force --force` inside the VM. That is gentler than a power loss: in one trial, and in three with a raw `reboot` system call, writes that were never synced survived. For this experiment only, the test harness sent SIGKILL to the VM process holding the disposable node's files. The checked-in tests do not signal host VM processes: process lookup and signalling are not atomic.

- In three SIGKILL trials on a single node, a synced file and rename survived each time. An unsynced new file was missing and an unsynced rename reverted to the old content.
- With the previous code, killing both VMs right after `create --workers 1` left the worker's `kubelet.conf`, `ca.crt` and kubelet `config.yaml` at 0 bytes, and `start` failed with `unexpected worker kubelet API endpoint`. After a 45-second wait the same files survived. With the flush in `create`, an immediate kill left them intact and `start` succeeded.
- An image pulled by the worker's kubelet shortly before the kill stayed listed, but its `busybox` binary was empty and pods failed with `exec format error`. Running `sync` in both nodes first prevented it. DockAir cannot flush pulls it does not perform, so the SIGKILL runs included an explicit sync after test image pulls.
- These losses were observed on workers. The control plane started in those runs; a single-node cluster losing files this way was not reproduced.
- Offline tests require a flush of every node after `create`, `load` and `start`, and an error when it fails. They failed before the change.
- With the experimental SIGKILL harness: `nativeKubernetesTwoNodeRecovery` passed in 123.770 s, `nativeKubernetesTwoNodeStorage` in 237.883 s, `nativeKubernetesStartAfterPowerLoss` in 235.407 s, `nativeKubernetesDynamicStorage` in 272.096 s and `nativeKubernetesDedicatedWorker` in 108.449 s.

## Worker-local dynamic storage through a two-node restart

December 27, 2026 (UTC), Apple Container 1.8.0, Kubernetes v1.35.5, kubectl 1.38.0, Helm 4.3.3. Both `helm template` renders (first and second prefixes) mounted the external `dockair-data` claim read-only. `nativeKubernetesTwoNodeStorage` passed in 248.115 s with the opt-in Rancher Local Path Provisioner v0.0.39 and the local reader chart.

- A fresh two-node cluster had no PV for the claim until a consumer ran on the worker. The writer synced a unique marker, then a second pod read it back.
- Helm installed the reader **before** both private VMs shut down. After `dockair k8s start`, both boot IDs changed, but the private kubeconfig path, PVC UID, bound PV name and UID, and reader Deployment UID stayed the same. The recovered container read the file and served it by name. After deliberate pod deletion the replacement had a different UID, was the sole ready Service endpoint on the worker, and also read and served the marker.
- Upgrade, rollback and uninstall preserved the data. The PV selected the worker's hostname. The backing directory was present on that VM, not on the control plane. Deleting the claim removed the PV and directory; a new claim got a different volume without the marker. The volume was neither a Mac bind mount nor replicated storage.

## Recovering both Kubernetes VMs

December 27, 2026 (UTC), macOS 27.3.1, Apple Container 1.8.0, Kubernetes v1.35.5. `nativeKubernetesTwoNodeRecovery` uses a fresh control plane and one dedicated worker. It verifies ownership and powers off the worker and then the control plane from inside their VMs. The old CLI refused to start this cluster. Apple’s service and the Mac stayed up throughout, so this tests simultaneous loss of both VMs, not a real Mac reboot.

The first implementation rewrote the kubelet endpoint but returned an error restarting the unit. A diagnostic run isolated the failure to systemd: immediately after VM bootstrap, `container exec` could edit the file but `systemctl` could not reach the manager. Three seconds later the unit was active. Waiting for the unit's LoadState to become `loaded` before requesting the restart fixed the race.

- Full restart passed in 131.472 s. Both boot IDs changed and the control plane had a new IPv4 address.
- Interrupting `start` when the control plane was up and the worker still stopped returned 130. A new CLI process resumed recovery; the full test passed in 132.521 s, again with a new control-plane address. The same private kubeconfig worked, the pre-outage Deployment and Service survived, and a new pod reached the Service by DNS on the first attempt. Service forwarding and local image imports also passed.
- Worker-only recovery passed in 108.385 s and single-node power-loss recovery in 159.445 s. No native test cluster or temporary image tag remained.
- Offline coverage exercises the guest script on a synthetic config with a stubbed systemctl. It checks repeat updates, unchanged unrelated fields, no stdout and refusal of missing, duplicate or foreign servers. Receipt tests simulate failed API readiness, an interrupted proxy rollout, a failed kubelet update, and another address change during unfinished recovery.

## Recovering a dedicated worker after power loss

December 27, 2026 (UTC), macOS 27.3.1, Apple Container 1.8.0, Kubernetes v1.35.5. In a fresh two-VM cluster, `nativeKubernetesDedicatedWorker` powered off **only** its worker with `systemctl poweroff --force --force`. The cluster became `degraded`, the API server still answered `/readyz`, and the previous CLI refused to start the worker. No Mac reboot or Apple service restart was involved.

After booting the worker, waiting for a new kubelet boot ID, the current address and Ready system pods was insufficient. A new BusyBox pod failed to resolve `web`. In two diagnostic runs, the same pod could reach the Service IP immediately but the first name lookup failed. Both CoreDNS pods were on the control plane. On the instrumented run:

- The control plane already routed the worker pod subnet via the worker's **new** VM address. The worker had no route to the control-plane pod subnet (`10.244.0.0/24`) at 07:15:11 or 07:15:19 UTC.
- The request by name failed at 07:15:12, succeeded on the next attempt at 07:15:25, and the route via the control plane was present at 07:15:27. The diagnostic loop was removed.
- Waiting for both kindnet routes before returning from `start` let the original single-attempt `wget -T 10` succeed without any change to its timeout. The first complete run passed in 107.722 s. Moving the client launch immediately after `start`, ahead of the boot ID check and idempotent second `start`, passed in 112.029 s on a fresh cluster. The kube-proxy ConfigMap revision did not change. The separate single-node `nativeKubernetesStartAfterPowerLoss` regression passed in 183.727 s.

Offline tests cover stale boot IDs, stale addresses, absent and old routes, stale proxy pods, an unready API server and refusal to boot a stopped control plane. These probes target Apple's default networking, not arbitrary CNI replacements.

## Detached exec fixture startup ordering

December 27, 2026 (UTC). [CI run 52069921642](https://github.com/fiztoz/dockair/actions/runs/52069921642) observed HTTP 200 before the fixture counted startup. The gateway releases the waiting request inside the runtime's `started` callback; the fixture used to count after that suspension. The original test passed locally while `detachedExecFixtureCountsStartupBeforeNotifyingTheGateway` failed deterministically inside the callback. Counting before notification keeps the pre-start check at zero and makes the count visible when the request returns. No gateway behavior or timeout changed.

## A dedicated Kubernetes worker

December 27, 2026 (UTC), macOS 27.3.1, Apple Container 1.8.0, Kubernetes v1.35.5, kubectl 1.38.0. `nativeKubernetesDedicatedWorker()` created a cluster with `--workers 1` through a private data directory: one control-plane VM (2 CPUs, 3 GiB) and one worker VM (2 CPUs, 2 GiB). Both nodes became Ready and were the cluster's only nodes. `dockair k8s load` copied a local image into both VMs, and a pod that used it ran on the worker. `dockair k8s start` refused the cluster with 501, naming the dedicated worker. `delete` removed both VMs, the record and the kubeconfig; the host kept only its ordinary containers. The test passed in 83.5 seconds.

## Oversized chunked uploads and the final 413

December 27, 2026, macOS 27.3.1, system curl 8.14.1. A 2 MiB chunked POST to `/v1.45/images/create?fromImage=alpine` exceeds the ordinary 1 MiB cap. The earlier declared-length fix did not cover this race. Twenty isolated runs of `imageCreateStillPullsAndImportNeedsFromSrcAndNoFromImage` passed, but against a private fixture gateway curl reported HTTP 100 and exit 55 (broken pipe) on 2 of 90 uploads at concurrency six and 5 of 128 at concurrency twelve. All 36 serial uploads passed.

LLDB stopped in `HTTPHandler.fail` with status 413 during body decoding. In eight raw-socket runs the next write failed but the complete JSON 413 was still readable. Skipping `Expect` did not prevent the broken pipe. The gateway had closed both directions before the uploader checked for a final response.

After half-closing the response side first, the same 254 curl uploads plus another 540 concurrent uploads all returned 413 with exit 0. All eight eager socket writers completed and read the rejection. `oversizedChunkedUploadCanReadTheFinalResponseWhileStillWriting` failed with EPIPE before the fix and now passes: the response ends without waiting for the upload, a trailing write succeeds and a client that keeps writing is cut off. The image-create test also checks zero bytes uploaded for a rejected declared length with `Expect: 100-continue` and a successful 2 MiB `fromSrc=-` import.

## Local HTTP Ingress through a LoadBalancer Service

December 27, 2026 (UTC), Apple Container 1.8.0, kubectl 1.38.0. `nativeKubernetesLifecycle` with `DOCKAIR_TEST_INGRESS=1` passed in 103.077 s. The [example](KUBERNETES.md#route-local-http-with-ingress) ran Traefik v3.8.3 on a disposable node. The Service had no external IP. Through a loopback forward, `demo.test/` returned `site`, `demo.test/api/version` returned `v1` and an unrelated hostname returned HTTP 404.

The first pass used the Service's node port directly. After disabling allocation and removing that port, the second forward created one temporary Service, served its first request without a client retry and returned 404 after the Ingress was deleted. Ctrl-C removed the temporary Service without adding a port to the original. On a separate test node, `kubectl auth can-i` confirmed the controller could list Secrets in `dockair-ingress`, not in `default`, and could not update Services in its own namespace. Both nodes were deleted.

## First connection to a temporary Kubernetes NodePort

December 27, 2026 (UTC), Apple Container 1.8.0. With a ready controller behind a Service without a node port, all three immediate first requests through fresh forwards reset. In three paired probes, the new NodePort itself refused TCP while the Mac listener reset the connection. Both began serving HTTP 200 within 0.2–0.9 s without replacing a pod. After adding a startup retry for refused handshakes, all six first requests succeeded with the expected body even though the simultaneous direct probes still saw refusal. Stopping each forward removed its temporary Service.

`kubernetesForwardKeepsTheFirstClientWhileTheTemporaryNodePortComesUp` failed before the change. With a listener delayed by 250 ms it now receives the original half-closed request once. Separate relay checks cover permanent refusal and shutdown during a pending retry.

## Dynamic storage on a single Kubernetes node

December 26, 2026 (UTC), Apple Container 1.8.0, Kubernetes v1.35.5 arm64, kubectl 1.38.0 and Helm 4.3.3. On a fresh test node with no StorageClasses or PVs, the [claim](../examples/kubernetes/dynamic/claim.yaml) and its consumer stayed Pending until the [provisioner](../examples/kubernetes/dynamic/provisioner.yaml) was installed. The resulting PV listed `dockair.local/node-path` as its provisioner. The class was not marked default. Kubernetes denied the controller permission to create pods in `default` and denied the helper permission to create pods in `dockair-storage`.

On a second disposable node, `nativeKubernetesDynamicStorage` with `DOCKAIR_TEST_HELM` passed in 303.373 s. No PV existed before the consumer. The claim UID, PV name and synced marker survived pod replacement, two forced power losses and Helm install, upgrade, rollback and uninstall. Deleting the claim removed both the PV and its directory, checked directly inside the node VM. A new claim with the same name got a new UID and PV and no old marker. This verifies the [opt-in class](KUBERNETES.md#provision-a-volume-on-demand), not a default provisioner or storage outside the VM.

## Helm lifecycle on the recovered node

December 26, 2026, Helm 4.3.3 and kubectl 1.38.0. `helm lint --strict` passed for the [volume reader](../examples/kubernetes/volume-reader). Rendering generated a Deployment and a Service with the requested prefix and read-only claim; an empty claim name failed rendering. With `DOCKAIR_TEST_HELM` set, `nativeKubernetesStartAfterPowerLoss` passed in 250.488 s on a second temporary cluster. After two node restarts the test installed the chart, upgraded its prefix and rolled back to revision 1. Requests through the ClusterIP Service returned `first`, `second`, then `first`, each with the original per-run marker. Uninstall removed both objects. A new pod verified the original claim UID and bytes before cluster deletion. This covers a local chart with a pre-existing claim, not general chart compatibility.

## Phase 5.6 static storage on a single Kubernetes node

December 26, 2026, macOS 27.3.1, Apple Container 1.8.0, kubectl 1.38.0. `nativeKubernetesStartAfterPowerLoss` passed in 171.907 s. The test created the [static PV and claim](../examples/kubernetes/volume.yaml), wrote a per-run marker through the claim, synced it and deleted the writer. Three new pods read the original bytes with the same claim UID: before power loss, after the interrupted start and repair, and after a second abrupt power loss and normal start. No pod rewrote the marker. The test deleted its temporary cluster. This is node-local storage, not a dynamic provisioner, a backup or multi-node evidence.

## Stopped containers after Apple service recovery

December 26, 2026, macOS 27.3.1, Apple Container 1.8.0. `serviceRestartLosesNativeStartDate` replaces a running fixture snapshot with the stopped, undated shape in Apple's `ContainersService.loadAtBoot` (lines 144–151). Before the fix the running gateway returned `created`, and a new gateway reported `restarting` indefinitely. Neither started the `always` container. The test covers all four policies, live and reopened gateways, an interrupted wait on either side of inventory, and policy updates before and after reconciliation. A separate regression covers manual stop, ownership, never-started containers, unknown exit status, wait and removal.

`make check` passed (1,174 Swift tests including 172 skipped, 183 Node.js, 41 Bun). `nativeGatewayRecoversAfterInvalidXPCConnections`, `nativeGatewayRestartRecovery` and `nativeSupervisionAndCompose` passed sequentially with build tests disabled on the same Mac. These exercise real XPC disconnects, private gateway restarts and supervision. The host's Apple service was not stopped.

## Recovery after an invalid XPC connection

December 26, 2026, macOS 27.3.1, Apple Container 1.8.0. `make check` passed (1,172 Swift tests including 172 skipped, 183 Node.js, 41 Bun).

In 20 runs with an anonymous XPC listener, closing a peer alone allowed the client to reconnect. After replacing the listener, the retained `XPCClient` repeatedly returned `Connection invalid` while new clients got replies.

`DOCKAIR_TEST_RUNTIME="$(command -v container)" make test-native FILTER=nativeGatewayRecoversAfterInvalidXPCConnections` exercises a private gateway and closes only the test's two client connections. With the old stored clients, the health check succeeded but both `docker ps -q` and `docker network ls -q` failed with `Connection invalid`. With per-call clients both commands passed, including ten repeat runs. Apple's service was not stopped; this tests connection recovery, not container survival or restart policies after a service stop.

## ORAS 1.5.0 for token logins

December 25, 2026, on the host of the entry [Registry logins for classic builds](#registry-logins-for-classic-builds). `make check` passed (1,171 Swift, 183 Node.js, 41 Bun).

Homebrew now installs ORAS 1.5.0, but `DOCKAIR_ORAS` accepted only 1.4.0. It now accepts 1.4.x and 1.5.x.

`python3 scripts/verify-registry-credentials.py --challenge tokens --oras /opt/homebrew/bin/oras` passed with ORAS 1.5.0. It covers logins with a refresh token and with a bearer token, pulls and pushes of a two-platform image, a push of its ARM64 part alone, and token servers on another origin, which got no request. A build without this change answered `501`. ORAS 1.4.0 was not tested again; its run is recorded [below](#docker-credential-helper-token-transfers).

With `--classic-build` added, the script repeats the build checks of the entry linked above with a refresh token as the login. It passed in 19 s, so token logins also work for private base images.

The same build includes the changes of every December 25 entry below. It also passed `nativeTestcontainersGo`, `nativeDockerCLI`, `nativeSupervisionAndCompose`, `nativeDockerBuildCachePrune` and the 15 native cases of the [Phase 2 profile](../scripts/verify-phase2.sh).

## Stopping the gateway during a pull

December 25, 2026, on the host of the next entry. `make check` passed (1,170 Swift, 183 Node.js, 41 Bun).

`dockair stop` reported success as soon as the socket was gone, although the gateway still waited for its requests. Apple's service does not cancel a pull, so that could take minutes, and until then `dockair start` failed with `another DockAir daemon owns …`. In this check the Docker CLI was interrupted during a pull that Apple's service kept retrying, and both commands followed at once:

| Command | Now | Before |
| --- | --- | --- |
| `dockair stop` | returned after 5.9 s; the gateway had ended | returned after 0.3 s; the gateway ended after 12.5 s |
| `dockair start` | worked | failed |

## Classic builds whose client leaves

December 25, 2026, on the host of the next entry. `make check` passed (1,167 Swift, 183 Node.js, 41 Bun).

As in Moby, a classic build now ends when its client closes the connection. DockAir noticed that only when it next wrote, so a build went on without its client during a quiet build, a stalled pull or a long silent step. The Docker CLI was killed during two builds:

| The build at that moment | Now | Before |
| --- | --- | --- |
| Waiting for a private registry that stopped halfway through a layer, with and without `-q` | contexts and partial downloads deleted after 0.05 s | still there after 20 s |
| `RUN sleep` in Apple's builder, with `-q` | step ended and context deleted within 0.1 s | both still there after 25 s |

Apple's build command keeps the finished image in a directory of its own and deletes that when it ends. DockAir used to kill the command as soon as a write to the client failed, and then the directory stayed in `~/Library/Application Support/com.apple.container/builder`. It now sends `SIGTERM` first, and `dockair build` does the same after Ctrl-C. Nothing remained there after the Docker CLI was killed during a silent step, during a step that writes, and while a finished image of 400 MiB was being loaded. Directories that earlier versions left there can be deleted while no build is running.

## Stalled pulls with a login

December 25, 2026, on the host of the next entry. `make check` passed (1,163 Swift, 183 Node.js, 41 Bun).

A download through Apple's image service fails once it has received nothing for 5 minutes. With the client's login, DockAir downloads the image itself through Apple's registry client. That client sets no limit once it is connected, so `docker pull` and a build with a private base image could wait forever. They now have the same limit. So does the request that a plain `docker pull` makes first, for the platforms of the image.

Docker's CLI ran four commands at the same time against a private HTTPS registry on the Mac that stopped answering:

| Command | The registry | Ended after |
| --- | --- | ---: |
| `docker pull` | never answered the first request for the image | 302 s |
| `docker pull` | stopped halfway through a layer | 302 s |
| `DOCKER_BUILDKIT=0 docker build --pull` | stopped halfway through a layer of the base image | 302 s |
| The same build with `-q` | the same | 302 s |

Each printed `received nothing for IMAGE in 5 minutes; the registry transfer stalled. Retry the pull`. No build context and no partial download remained.

Unit tests cover the platform request, and a client that reads no progress, such as a suspended `docker pull`: that is not a stall. Time that the Mac sleeps counts towards the limit, but a pull fails only after 30 seconds awake without data, because its connection may have survived. That was not tested with a real sleep.

## Logins from docker-java

December 25, 2026, on the host of the next entry. `make check` passed (1,158 Swift, 183 Node.js, 41 Bun).

docker-java writes every login field, and `null` for each one without a value. The code of docker-java 3.7.1 in Testcontainers for Java 2.0.5 made this `X-Registry-Auth` for a pull:

```json
{"username":"fixture","password":"unused","email":null,"serveraddress":"ghcr.io","auth":null,"registrytoken":null,"identitytoken":null,"stackOrchestrator":null}
```

DockAir answered `400` with `invalid registry authentication fields`. Docker's Go code reads `null` as an empty string, and DockAir now does too.

`python3 scripts/verify-registry-credentials.py` sends the logins, pushes and pulls that it makes itself with these fields. It passed in 17 s, with a Basic and with a Bearer registry. The same script stops at the first login with the `400` on a build of `9d11e71`.

## Registry logins for classic builds

December 25, 2026, Apple Silicon, macOS 27.3.1 (26C91), Apple Container 1.8.0, Docker CLI 29.10.2, with a VPN as the default route. `make check` passed (1,157 Swift, 183 Node.js, 41 Bun).

Before the fix DockAir refused every classic build that carried a login, even one for a registry that the build did not use. `DOCKER_BUILDKIT=0 docker build` and docker-py send all saved logins. docker-java sends those written in the Docker config, but not those of a credential helper.

`python3 scripts/verify-registry-credentials.py --classic-build` passed in 41 s, with a Basic and with a Bearer registry. Every private image existed only on that registry:

- Logins for two other registries, one of them a token, changed nothing. A wrong password ended the build with the registry's `401` and stored no image.
- One build used a base named by a build argument, a `COPY --from` image, and four platforms of one index: arm64, amd64 (written `--platform=amd64`), 386 and arm/v7. Another used a digest. The files in the results came from the right images.
- After the tag had moved, a build used the stored base and sent the registry no request, although the login was now a token that DockAir cannot use. `--pull` fetched the new image.
- `RUN --mount=from=tools` worked with a private image as the stage `tools`. With the image named in the mount itself, BuildKit tried to fetch the layers inside the builder and failed, although the image was stored on the Mac.
- `--pull` also refreshed an image that only a mount names. A build of DockAir without that step finished with the old image from the builder's cache.

| Client test with saved logins in its Docker config | Now | Before |
| --- | --- | --- |
| `nativeTestcontainersPython` | passed, 70.632 s | `501`, `per-request registry authentication for classic builds` |
| `nativeTestcontainersJava`, with an empty Docker Hub entry | passed, 60.021 s | `400`, `invalid registry authentication fields` |

The reader that finds the images in a Dockerfile was compared with BuildKit 0.34.1's own parser, lexer and stage graph in the image resolution of container-builder-shim 0.13.3. Of 1,500,000 generated Dockerfiles BuildKit accepted 798,667, and the answers were the same for all but 10,765 of them. In 9,993 an image or platform was not ASCII text, which BuildKit refuses in its next step; DockAir then leaves the pulls to the builder and says so. The other 772 had unusual white space or characters outside ASCII in a flag or in the escape directive (595), a suffix pattern that ends in a backslash under the directive ``# escape=` `` (103), `<<<` or an escaped `<<` before a heredoc (67), or a platform whose architecture is a single dot (7). The comparison is not part of the repository.

Twenty-nine files made to be expensive were read or refused in at most 0.2 s and 50 MB, among them 3,000 nested variables, arguments that double 700 times, 8,192 `*` in a pattern that is used 1,000 times, and 1,000 names of 8 KiB. Files full of combining characters, which Swift compares slowly, took at most 0.03 s. DockAir does not read a file of 16 KiB or more, which Apple's CLI refuses.

Apple's lookup can find an older image for a name after a pull. For this check, a locally built `hello-world:linux` was tagged with a second name before a build with `--pull` fetched the real one. `FROM docker.io/library/hello-world:linux` ended with the name of the older image. `FROM hello-world:linux` built, with the files of the new image, because the lookup prefers the older image only for a name with its registry.

Not tested: a real registry account.

## Build contexts of clients that leave

December 25, 2026, Apple Silicon, macOS 27.3.1 (26C91). `make check` passed (1,134 Swift, 183 Node.js, 41 Bun).

A classic build unpacks its context into `DATA_DIR/builds`. If the client left after that but before the response started, the files stayed there. Now the response owns them, as it does for image save and export. A unit test covers this and a normal build; on `9d11e71` it fails in the first case.

Contexts that an earlier version left behind stay in `~/.dockair/builds`. While DockAir is stopped, everything in that directory can be deleted.

## LinuxPod on Apple Container 1.8.0

December 25, 2026, Apple Silicon, macOS 27.3.1 (26C91), Apple Container 1.8.0, Containerization 0.60.1, with a VPN as the default route. The bundle from `make pod-bundle` was installed with `install.sh --with-pod` into a private prefix. `runtime/pod/verify-installed-compose.py --dockair PREFIX/bin/dockair` then ran PostgreSQL 17.6 and a Python client in pods, once per profile:

| Profile | Result | Covers |
| --- | ---: | --- |
| Default | passed, 73 s | Shared loopback, separate PID namespaces, repeated `up`, an app update beside a running database, stop and start, a volume that outlives its VM |
| `--live-follower --live-owner` | passed, 139 s | Services added to a running pod, a second VM on the project network, DNS both ways, a published port, a gateway restart |
| `--replace-owner dockair` | passed, 146 s | Moving a worker VM between project networks with DockAir's Compose |
| `--replace-provider docker` | passed, 129 s | Moving a running database and its follower with Docker Compose while another VM keeps its connection |

No container, network, volume or private directory remained. Not rerun on 1.8.0: Dev Containers and VS Code with the pod backend, and the other scripts in `runtime/pod`.

## Phase 5.5 starting a stopped cluster

Apple Silicon, Apple Container 1.8.0, `kindest/node:v1.35.5`, kubectl v1.38.0. December 23, 2026 on macOS 27.3 (26C62) without a VPN, and December 25 on macOS 27.3.1 (26C91) with a VPN as the default route. `make check` passed (1,133 Swift, 183 Node.js, 41 Bun).

Measured first, on December 23, on one temporary cluster whose node was powered off without a shutdown (`systemctl poweroff --force --force` in the node) three times:

- `ContainerClient.bootstrap` started the node each time and the API server answered after about 5 s. The node's address changed at every boot (`.139`, `.140`, `.141`, `.142`). The published API port and kubeconfig stayed valid, and a ConfigMap written just before the power-off was there.
- After the first two boots Services and cluster DNS did not recover, for over four minutes in the second. kube-proxy still dialed the first address, from its ConfigMap, and the node had no Service rules.
- With `127.0.0.1` in that ConfigMap and kube-proxy restarted, 41 rules appeared and DNS answered. The third boot recovered without another change, 40 s after the start.

On December 25 `nativeKubernetesStartAfterPowerLoss` passed on the final code in 122.178 s. It cuts the node's power twice:

- The first `dockair k8s start` was interrupted as soon as the node ran and exited 130. A second one found the node running, finished the repair and returned after 37 s. The node had a new address, the kubeconfig was the same, the ConfigMap was there, and a new pod reached a Service by name.
- After the second power loss `start` took 41 s, and another new pod reached the Service.

`nativeKubernetesLifecycle` (69.381 s, with its Service forwards) and `nativeKubernetesInterruptedCreate` (43.661 s) passed too. No cluster or node remained. By hand on December 23, with another program listening on the cluster's API port, `start` failed with `Address already in use` and left the cluster stopped; it started once the port was free.

Offline tests cover ownership, a CLI that does not match the service, a failed or short-lived boot, a request that the service misses, the kube-proxy change, a kube-proxy restart that fails or is interrupted, and pod status left from before the stop.

A review before the release found that the first version could store the new address, fail to restart kube-proxy and never try again, and that a second `start` could report success before DNS answered.

The lock of a `dockair k8s` operation could outlive it: a process that is being spawned shares its parent's open files for a moment, so closing the lock file did not always release it. In a small program that spawned processes meanwhile, the lock was still held after 2,557 of 18,107 closes, and after none with an explicit unlock.

Not tested: an actual reboot of the Mac or a restart of Apple's service.

## Native matrix on Apple Container 1.8.0

December 23, 2026, Apple Silicon, macOS 27.3 (26C62), Apple Container 1.8.0, Docker CLI with Buildx 0.39.1 and Compose 5.8.1, no VPN connected. Code of `ab2a300`, one `swift test` pass per case, with each result read from its xUnit report. 89 cases passed:

| Selection | Passed |
| --- | ---: |
| No opt-in flag (some of these use fixtures, not a VM) | 48 |
| `DOCKAIR_TEST_BUILD=1` | 5 |
| `DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_DEVCONTAINERS=1` | 5 |
| `DOCKAIR_TEST_TESTCONTAINERS=1` (Node.js, Go, Java, Python) | 7 |
| `DOCKAIR_TEST_COMPOSE_ENGINE=1` | 10 |
| Container list, size, filters, top and diff; network list; image history and save | 11 |
| `DOCKAIR_TEST_HOST_DNS=1`, `DOCKAIR_TEST_STRESS=1`, `DOCKAIR_TEST_IMAGE_RETAG=1` (each alone) | 3 |

Two results needed a second run:

- `nativeTestcontainersPython` first failed two of its 17 tests. Neither involved the runtime. docker-py read the host's saved registry logins, because the test's private Docker config directory was empty, and DockAir refuses a classic build that carries credentials. kafka-python 3.0.13 never tried `127.0.0.1` after `::1` refused it: without DockAir, an IPv4-only listener received no connection through `localhost`. With a private `config.json` and an IPv4 address for Kafka, all 17 passed. The first limit is [gone](#registry-logins-for-classic-builds) since December 25; [the second](TESTCONTAINERS.md#testcontainers-for-python) remains.
- `nativeDockAirComposeOfflineNodeDependencies` needs `node:22-alpine` in the image store and passed once it was pulled.

Containers, networks and volumes matched the state before the run. Pulled base images stayed cached.

Not run: `nativeTestcontainersDotNet` (no .NET SDK on this host), `nativeImagePrunePrimitivesUntagOneExactReference` (it collects garbage in the shared image store), the system-resolver DNS case, the remaining single-feature flags and the guest research images. LinuxPod ran [later](#linuxpod-on-apple-container-180). The Kubernetes cases passed on 1.8.0 on December 22.

## Image save without the absent platforms

December 22, 2026, Apple Silicon, macOS 27.3 (26C62), Apple Container 1.8.0. `make check` passed (1,123 Swift, 183 Node.js, 41 Bun).

Before the fix, `docker save` failed with `content with digest sha256:…` for 13 of the 22 tagged images on this host: each was pulled for one platform. Apple's `container image save` failed the same way on `redis:7-alpine`.

- `nativePartialImageSaveRoundTrip` loads an image whose index lists an absent platform, saves it, removes it and loads the archive. The image ID and the layer come back. It fails on the old code at the save.
- Read-only, through a private gateway: all 22 images saved (3.6 GB). Every blob matched its digest, every included manifest was complete, and each root digest was the image ID.
- `redis:7-alpine` under a temporary tag was saved, untagged, reloaded and run.
- The archive of `python:3.12-alpine`, which is stored for every platform, has the same file names as Apple's archive.
- `nativeDockerImageSave` (with `redis:7-alpine`), `nativeDockerCLI`, `nativeDockerImportRoundTrip`, `nativeReusedImageNamesStayExact`, `nativeDockerContainerDiff`, `nativeDockerBuildxDigestOnlyBaseAndTarExport`, `nativeDockerCommitRoundTrip` and the three `nativeDockerLoad…` tests passed.

Not tested: loading such an archive into another Docker engine, and a data directory on a different volume.

## Phase 5.4 local images

December 22, 2026, Apple Silicon, macOS 27.3 (26C62), Apple Container 1.8.0, `kindest/node:v1.35.5` (containerd 2.3.1), kubectl v1.38.0. `make check` passed (1,121 Swift, 183 Node.js, 41 Bun).

Measured first, on one temporary cluster:

- Selecting `linux/arm64` cut the `alpine:3.22` archive from 29,871,616 to 4,147,200 bytes. An archive with every platform also imported.
- `container exec -i` carried 2 GiB into the node in 3.98 s. Importing `mongo:5.0` (283,026,432 bytes) took 0.88 s.
- A truncated archive, and a client killed halfway, left no image in the node. Killing the client ended `ctr` within a second.
- A pod with the default policy for `:latest` failed with `ErrImagePull` although the image was loaded.

`nativeKubernetesLifecycle` passed twice with the new steps (102.082 s, then 65.622 s after review fixes): `dockair k8s load` of a local tag, a pod with `imagePullPolicy: Never`, a second load of another image under the same tag, and a new pod that ran the second image. `nativeKubernetesInterruptedCreate` passed twice (39.918 s and 45.356 s).

## Exact image names

December 22, 2026, Apple Silicon, macOS 27.3 (26C62), Apple Container 1.8.0, Docker CLI through a private gateway.

`nativeReusedImageNamesStayExact` drives the Docker CLI: import, save, remove, load, tag to a second name, remove the first name and reuse it for Alpine. `inspect`, `save` and `create` then used the imported image on the old code (seven failed checks). They now use Alpine, except that `create` refuses, because Apple's helper still picks the other image. Before the fix, `docker push` of the reused name contacted the other tag's registry; the fix for push is covered only by the shared lookup's offline test, not by a native push.

`nativeDockerCLI`, `nativeDockerImportRoundTrip`, `nativeDockerImageSave`, `nativeImagePrunePrimitivesUntagOneExactReference`, `nativeDockerContainerDiff`, `nativeDockerBuildxDigestOnlyBaseAndTarExport` and `nativeCreateDuringImageRetag` (alone) passed on the final code. Three catalog or toolchain checks failed identically with the old lookup: `nativeBuildxPublishesWithWorkerScopedRegistryTLS` (a Go module is not cached), `nativeImageIdentityMatchesExistingCatalog` (needs an image with several tags) and `nativeImageListCreationTimeFilters` (expects images that `docker images` did not list on this host).

## Phase 5.3 Services on loopback

December 22, 2026, Apple Silicon, macOS 27.3 (26C62), Apple Container 1.8.0, `kindest/node:v1.35.5`, kubectl v1.38.0, no VPN connected. `make check` passed (1,115 Swift, 183 Node.js, 41 Bun).

Measured first, on one temporary cluster: the Mac reached a `NodePort` at the node's address in about 0.7 ms per request; a ClusterIP address timed out, because the Mac routes it to its default gateway; `kubectl port-forward` sent six of six requests to one pod and ended when that pod was deleted; a `NodePort` twin with an owner reference disappeared when the original Service was deleted. `container stop` and `container start` both reported the cluster's node as not found.

`nativeKubernetesLifecycle` passed twice (85.106 s, then 78.332 s on the final code), with each `dockair k8s forward` a separate process:

- A `NodePort` and a ClusterIP Service answered on `127.0.0.1`. The first added nothing to the cluster.
- After every pod was deleted, the same forward returned a new pod's name.
- Ctrl-C exited 0 and closed the port. After `SIGKILL`, the leftover twin was removed by the next forward.
- `dockair k8s delete` closed two open forwards, both exiting 0, before it deleted the cluster.

`nativeKubernetesInterruptedCreate` passed twice (70.767 s and 64.515 s): Ctrl-C during `create` left no cluster and no record. The Bun verifier passed after its process handling changed (Ready in 28.170 s, 1,630,498,816 bytes node memory sample). No cluster or node remained.

Offline tests cover a client that half-closes and reads late (it lost the end of its reply before a fix), refusal to shadow another listener, refused connections, a deleted Service, a killed forwarder, a failed cluster deletion with a forward open, and proxy variables. Not tested: forwarding with a VPN connected, a real proxy, and `LoadBalancer` Services.

## Phase 5.2 `dockair k8s` lifecycle

December 22, 2026, Apple Container 1.8.0. `nativeKubernetesLifecycle` passed in 63.738 s: `dockair k8s create` produced a running single-node cluster with a private kubeconfig, `kubectl get --raw=/readyz` returned `ok` through that file, a second DockAir data directory could not delete the cluster, and the owning directory deleted it. No cluster or node remained, the second directory's kubeconfig file was unchanged, and the default kubeconfig's metadata was unchanged. Six offline `KubernetesTests` cover replacement clusters, unexpected workers, interrupted creation, service outages, failed deletion and unsafe kubeconfig permissions.

## Apple Container 1.8.0 migration

December 22, 2026, Apple Silicon macOS 27.3 (26C62). Verified Apple's signed, notarized 1.8.0 package against its published SHA-256. The CLI, package receipt and running API server reported 1.8.0 (commit `762220b` for the binaries). Started the service with kernel installation disabled; no system reset. The source build still reports DockAir 0.21.0, but unlike the published 0.21.0 binary it reports `Apple Container Swift/XPC 1.8.0` in the Docker version response. Docker negotiated Engine 26.1.0 / API 1.45.

- `make build` and `make check` passed (1,091 Swift, 183 Node, 33 Bun). The separate pod supervisor built and passed its signing checks against Containerization 0.60.1. This was not a LinuxPod runtime test.
- Eight filtered native tests passed: `nativeDockerCLI`, `nativeInteractiveDockerCLI`, `nativeStopSignalAndTimeout`, `nativeStoppedContainerArchives`, `nativeDockerImportRoundTrip`, `nativeDockerLoadClassicImagesSharingAStoredLayer`, `nativeDockAirComposeDNSLifecycle` and `nativeDockAirComposeNamedVolumeLifecycle`. The two Compose cases ran with `DOCKAIR_TEST_COMPOSE_ENGINE=1`. The full native matrix, private registry checks and guest research images were not rerun.
- The [Kubernetes verifier](KUBERNETES.md) passed standalone (77.738 s to Ready, 1,553,612,800 bytes node memory sample) and with the installed DockAir build (58.317 s, 1,625,632,768 bytes). On both runs, Service DNS, ClusterIP and API proxy returned the marker. The ARM64 OCI import ran with `imagePullPolicy: Never`, without sharing the host image store. No cluster remained. After the build run, host image and container IDs, builder state and default kubeconfig metadata matched the baseline.

## December 22, 2026 — Phase 5.1 local Kubernetes

[Standalone verifier](KUBERNETES.md) on Apple Silicon, macOS 27.3 (26C62), Apple Container CLI/server 1.7.1, default `kindest/node:v1.35.5`, kubectl v1.38.0, DockAir 0.21.0 and Buildx 0.39.1. These specific commands passed despite the client/server minor-version gap; this is not a general skew guarantee. This baseline predates the separate 1.8.0 migration above.

| Single node (2 CPUs, 3 GiB) | Create to Ready | Node memory sample |
| --- | ---: | ---: |
| Standalone, node image initially absent | 79.978 s | 1,660,960,768 bytes |
| With DockAir build, node image cached, final run | 56.234 s | 1,753,456,640 bytes |

Both runs returned the expected per-run marker through Service DNS/ClusterIP from a second pod and the pod API proxy from the Mac. For the build check, a 4,136,960-byte OCI archive reached the node intact by byte count and tar index, but the default `ctr` transfer path twice failed to initialize the unpacker. With the same input, `--local --snapshotter native` succeeded. Two complete build runs then passed the marker check with `imagePullPolicy: Never` and host image sharing off.

The final check left zero clusters, no test node, matching host image and container IDs and unchanged default kubeconfig metadata. The initially stopped builder was returned to stopped separately. The pulled node image stayed cached.

## December 21, 2026 — macOS 27.3 bridge reuse

On Apple Silicon, macOS 27.3 (26C62), stock Apple Container 1.7.1 and vminit 0.54.0, the [two-network CLI probe](NETWORK_BRIDGE_COLLISION.md#upstream-state) passed both teardown orders twice. With the installed gateway's default anchor retired, `nativeConcurrentNetworkStartupIsolation` passed serial once and overlap twice. After adding an explicit start/stop of the app to prime `default`, overlap passed twice more (16.392 s and 10.357 s). DNS answered before and after resolver restart, published HTTP survived peer teardown, and both final native inventories matched their baselines.

A separate Docker Compose 5.8.1 smoke test used a private development gateway **without** an anchor override. `/dockair/status` reported `disabled`. A managed Alpine peer started before a `network_mode: bridge` Python HTTP server. Peer DNS resolved and loopback HTTP passed before and after removing the peer project and its network. The installed gateway and anchor were restored; the two pulled base images stayed cached. No Container upgrade or service restart was needed.

`make check`: 924 Swift tests passed, 166 skipped, 183 Node and 15 Bun tests passed. Earlier-host policy and override behavior were tested with injected versions, not a second Mac.

On November 28, the stock Phase 2 profile passed all 15 named cases, including
service DNS, published ports across another network's lifecycle and Compose
Watch. The preflight and postflight matched the original 41 image references
and digests, one stopped builder, one network and zero volumes. Separately,
`make check` passed 888 Swift tests, 183 Node tests and 15 Bun tests. Its
default configuration skipped 165 opt-in Swift tests. The release binary
also passed installation and removal in an isolated prefix. The installed
CLI matched the binary used for the native hook verification byte for byte.
[Run the stock profile](PHASE2.md#run)

Later on November 28, after the pipe-read and Compose field changes, the
profile ran twice more. The first run stopped at the service DNS case: the
host could not send to the helper on a new network (`Broken pipe`), with no VPN
connected. A fresh network accepted host traffic straight afterwards, and the
next full run passed all 15 cases. The preflight and postflight both recorded
41 images, two containers, one network and zero volumes. This matches the
Apple vmnet bridge fault described in [NETWORK_BRIDGE_COLLISION.md](NETWORK_BRIDGE_COLLISION.md).
`make check` passed 1069 Swift tests, 183 Node tests and 15 Bun tests.

## Official Dev Container templates

Between November 29 and December 2, 2026, the 40 templates in
devcontainers/templates at 21724ab ran through Dev Containers CLI 0.89.0 and a
private gateway on stock Apple Container 1.7.1. The harness repeated that
repository's CI steps (`.github/workflows/test-pr.yaml`):

1. Substitute each option's default.
2. Copy `test/<id>` and `test-utils.sh` into `test-project`.
3. Run `devcontainer up --id-label test-container=<id>`.
4. Stub the extension folders.
5. Run the template's `test.sh` through `devcontainer exec`.

It then removed the template's containers, Compose networks and volumes, and
any image the template had added. Client tools ran with a scratch `HOME`, so a
host-side `initializeCommand` could not touch the real home folder. The ten
templates that use `network_mode: service:db` each ran on a fresh pod gateway
(`DOCKAIR_ENGINE_POD_PROJECT` and `COMPOSE_PROJECT_NAME` both set to `<id>-dc`), with a pod
bundle built from the same checkout.

The initial sweep included the fixes in `dbadee9`, `61f80bf` and `5aa22e1`.
It recorded the following results for the 37 ARM64 templates before the
[Conda follow-up](#conda-follow-up-on-december-2).

- **27 passed on a stock gateway** (the initial 26 plus `miniconda`, which passed `up` in 66.5 s and `test.sh` in 0.5 s with Python 3.14.7 and Conda 26.7.3).
- **7 passed on pod gateways** (the initial 6 plus `dotnet-postgres`, which passed `up` in 60.8 s across all 20 cold layers and `test.sh` in 16.3 s).
- **3 externally blocked (0 DockAir issues):**
  - `anaconda`: failed in Apple Container's image service with `mcr.microsoft.com` HTTP/2 `Cancel` across 5/5 pull attempts. An earlier pull that completed reached export and hit a >2 GiB `FileHandle.write` `EINVAL` in `extractBuild` (`Build.swift`), fixed in `61f80bf` and verified end-to-end on a live offline 2160 MiB single-layer Buildx build, load and `docker run` (`61.7 s`, `stat -c %s /big.bin` = 2,264,924,160).
  - `miniconda-postgres` and `anaconda-postgres`: both pair `image: postgres:latest` (Postgres 18, declaring `VOLUME ["/var/lib/postgresql"]`) with `postgres-data:/var/lib/postgresql/data`, which upstream Postgres 18's `docker-entrypoint.sh` exits 1 on (`docker-library/postgres#1259`; `postgres` and `go-postgres` mount `/var/lib/postgresql` and `dotnet-postgres` pins `postgres:14.3`), in addition to intermittent `mcr.microsoft.com` HTTP/2 `Cancel` pulls. Once VPN was closed, `miniconda-postgres` completed `conda env update` against `repo.anaconda.com` in 42.9 s and exported its image cleanly, and DockAir's nested pod mount check was fixed in `5aa22e1`.

The `docker-existing-*` templates ran with a minimal Dockerfile or Compose file, because upstream CI skips them. Three templates have no arm64 image and were not counted:

- `powershell` (`mcr.microsoft.com/powershell:lts-debian-12`)
- `universal` (`devcontainers/universal:6-linux`)
- `dotnet-mssql` (`mssql/server:2019-latest`, behind the arm64-only pod gateway)

The built-in builder's cache grew to 34 GB during the sweep. `docker builder prune --all` through DockAir returned that space to the Mac.

Earlier runs in the same sweep found the DockAir gaps fixed across these commits:
- `seccomp=unconfined` from the Go, Rust and C++ images, refused before.
- The 72-character `dind-var-lib-docker-${devcontainerId}` volume.
- The docker-in-docker Feature. Its inner `dockerd` stopped first on
  `chmod /var/lib/docker: operation not permitted` (a shared directory), then on
  read-only `/proc/sys/net/ipv4/ip_forward`.
- Apple's 1 GiB default VM: minikube refused to start (`RSRC_INSUFFICIENT_CONTAINER_MEMORY`, 1800 MiB required) and `yarn` was
  killed in typescript-node.
- `docker pull` waiting for hours on a stalled Apple image transfer.
- BuildKit's `failed to copy: ... only one connection allowed` in
  miniconda-based and dotnet-postgres builds (`25d230c`: raised `controlFrameRateLimit` to 8192/ms after tracing NIO's `ExcessiveControlFrames` heuristic on gRPC PINGs).
- `dotnet-postgres`'s `failed to copy: the connection is draining` (`dbadee9`): cold 20-layer `oci-layout://` exports cancelled ~220–238 `Content/Read` streams with `RST_STREAM(0x8 CANCEL)`, tripping NIOHTTP2's default 200/30 s `streamResetFrameRateLimit` (`ExcessiveRSTFrames`) at reset #201. Raising `streamResetFrameRateLimit` to 8192/ms passed 3/3 cold 20-layer repros (previously failing 10/10) and full `dotnet-postgres` `up` + `test.sh`.
- Large (>2 GiB) OCI layer export `EINVAL` exposed by `anaconda` (`61f80bf`): `extractBuild` wrote full mapped slices in a single `FileHandle.write`, exceeding macOS `write(2)`'s `INT_MAX` cap. Writing in 16 MiB chunks passed a live 2160 MiB single-layer Buildx export/load/run.
- Nested mounts in Engine-managed pods exposed by `miniconda-postgres` (`5aa22e1`): `EnginePodMember.swift` and `runtime/pod/host.py` rejected parent/child destinations instead of sorting shallowest-first. Relaxing to exact duplicates and sorting by path depth passed live reverse-ordered nested ext4 pod mount verification (`/mnt/p` + `/mnt/p/child` and `/var/lib/postgresql` + `/var/lib/postgresql/data` on distinct `/dev/vd*` devices in `/proc/mounts`).

Unit test totals after `5aa22e1`: **1085 Swift tests** (`swift test`) and **59 Python pod tests** (`unittest discover -s runtime/pod`), all passing with zero warnings.

Registry transfers from `mcr.microsoft.com` repeatedly failed in Apple's image service with
`StreamClosed(... HTTP2ErrorCode<0x8 Cancel>)` after one to three minutes. Apple's
`container image pull` failed the same way, while a plain HTTP/1.1 download of the same layer
from the same CDN host streamed steadily. The go, dotnet and miniconda images transferred on passing attempts.

```sh
python3 -I examples/devcontainers/run-templates.py --dockair .build/release/dockair \
  --templates ../templates --out results.jsonl alpine debian ...
python3 -I examples/devcontainers/run-templates.py --dockair .build/release/dockair \
  --templates ../templates --out pod.jsonl --pod-host bin/dockair-pod/host.py postgres php-mariadb ...
```

[Harness](../examples/devcontainers/run-templates.py) · [Template results](DEVCONTAINERS.md#official-templates)

### Conda follow-up on December 2

The follow-up used the same upstream revision, `21724ab`, and its original
`test.sh` files on Apple Container 1.7.1. In the two PostgreSQL projects the
only template edit was the named volume target in `.devcontainer/docker-compose.yml`,
from `/var/lib/postgresql/data` to `/var/lib/postgresql`. Both used fresh
volumes. The image reference stayed `postgres:latest`. In a separate pod,
the database reported `server_version_num=190000`, used
`/var/lib/postgresql/19/docker` and returned 42 from a SQL query.

| Template | Gateway | Result |
| --- | --- | --- |
| `anaconda` | Stock | The unchanged template completed `up` in 185.5 s. Its `test.sh` passed in 0.9 s with Python 3.12.3 and Conda 26.1.1. All individual checks passed. |
| `miniconda-postgres` | Pod | `devcontainer up` passed in 93.8 s and upstream `test.sh` passed in 1.8 s. Python 3.14.7 queried PostgreSQL and Matplotlib created `plot.png`. |
| `anaconda-postgres` | Pod | `devcontainer up` passed in 101.3 s and upstream `test.sh` passed in 1.7 s. Python 3.12.3 queried PostgreSQL and Matplotlib created `plot.png`. |

Both ARM64 base images were loaded under their original Microsoft tags after an
HTTP/1.1 transfer. For Anaconda's 3,032 MiB layer the verifier used byte-range
downloads and checked the assembled layer's SHA-256 against the ARM64 manifest.
Apple's native image store retained the upstream index digests.

| Microsoft image | Registry and native index digest |
| --- | --- |
| `mcr.microsoft.com/devcontainers/anaconda:1-3` | `sha256:0044470ea727e7da77fc322ba5632c4edb62fd66156e7d51aec6cc8b230612d5` |
| `mcr.microsoft.com/devcontainers/miniconda:1-3` | `sha256:94664867d503ef3f18b317cea05090a26b6bac1a9adce64a2f9c89afcc960f97` |

After project cleanup the 39 user-visible image names and digests matched the
starting inventory. The Apple service reported 41 images including internal
images. Both original containers were stopped, one native network remained
and there were no native volumes.
[Run a generated Conda project](DEVCONTAINERS.md#run-a-generated-conda-project)

## Dev Containers property matrix

On November 29, 2026, Dev Containers CLI 0.89.0 passed the property verifier on
stock Apple Container 1.7.1 through a private gateway, in 66 seconds. It ran
five scenarios:

- **Image config.** Base `alpine3.22` with `containerEnv`, `remoteEnv`, `containerUser`, `remoteUser`,
  `userEnvProbe`, a custom `workspaceMount` and `workspaceFolder`, read-only
  bind, named volume and tmpfs mounts, and `runArgs` for a user network,
  `NET_ADMIN`, `host-gateway`, an env file, `--shm-size`, `--hostname` and
  `--memory`. It also set `init`, `capAdd`, `seccomp=unconfined`,
  `apparmor=unconfined`, both `appPort` forms, every tool-only property and an
  unknown key. Each effect was checked inside the container or in Docker
  inspect: variables substituted, the 66-character `${devcontainerId}` volume
  mounted, the guest reported `Seccomp: 0` and both capabilities, and the host
  ports answered. `hostRequirements.cpus: 6` sized the VM to 6 CPUs, which the
  guest reports as 7 because Apple adds one vCPU of overhead. The explicit
  `--memory` won over `hostRequirements.memory`.
- **Lifecycle.** `initializeCommand` ran on the Mac and every in-container hook
  ran in its string, array or parallel object form. `onCreateCommand` received
  the `--secrets-file` value. A second `up` reused the container and reran only
  `postAttachCommand`. After `docker stop`, `up` ran `postStartCommand` again
  because inspect reported the new start time. `run-user-commands`, `set-up`
  and a terminal `devcontainer exec` (`/dev/pts`) succeeded.
  `--remove-existing-container --skip-non-blocking-commands` stopped at
  `waitFor`.
- **Dockerfile config.** A `# syntax=docker/dockerfile:1` Dockerfile with a
  target and build args, plus a local Feature contributing `containerEnv`,
  `capAdd`, `securityOpt`, `init`, an entrypoint, a 68-character
  `${devcontainerId}` volume and `postCreateCommand`.
  `hostRequirements.memory: 5gb` without a limit gave the guest 5 GiB.
- **Compose config.** Two Compose files with `runServices`, a local Feature built
  through Docker Compose and Bake, sibling DNS and an 89-character
  project-scoped volume.
- **amd64-only image.** `amd64/alpine:3.22` ran as x86_64 under Rosetta in a 4 GiB
  VM, the Dev Container minimum when nothing sets a size. Adding a
  Feature failed with BuildKit's `no match for platform`, as with Docker on
  Apple Silicon.

The native containers, networks, volumes and images then matched the
inventory taken before the run.

```sh
DOCKAIR_TEST_DEVCONTAINERS_PROPERTIES=1 DOCKAIR_TEST_BINARY=$PWD/.build/release/dockair \
  make test-native FILTER=nativeDevContainersPropertyMatrix
```

[Native verifier](../examples/devcontainers/verify-properties.mjs) · [Property support](DEVCONTAINERS.md#devcontainerjson-property-support)

## Compose label files

On November 28, 2026, DockAir Compose and Docker Compose 5.8.0 each passed
the label file verifier on stock Apple Container 1.7.1, in 10.9 and 12.9
seconds. The service read two label files in order, and its inline label
overrode both. An edit that only added a comment kept the container.
Changing a label value replaced the container, and a `docker ps` label
filter moved to the replacement. Moving the second file away made `up` fail
with a message that named the file, and the running service kept its ID.
Pointing the service at the moved file's new path replaced the container.
A detached one-off from `run` carried the same labels and matched the same
filter. Each client removed its project. Afterwards the native containers,
networks, volumes and images matched the inventory taken before both runs.

The focused Swift test checks the same ordering and recreation rules
against the gateway's fixture runtime. It also covers an empty value,
a reserved `io.dockair.` key in a label file and a normalized project
whose label file was deleted before `up`. It passed in 0.3 seconds. Build the
release CLI, keep `alpine:3.22` cached and run:

```sh
make test FILTER=composeLabelFilesUseOrderedResolvedLabelsAndRecreateOnSourceChanges
python3 examples/compose-rebuild/verify-label-files.py --client dockair --dockair .build/release/dockair
python3 examples/compose-rebuild/verify-label-files.py --client docker --dockair .build/release/dockair
```

[Native verifier](../examples/compose-rebuild/verify-label-files.py) · [Label usage](COMPOSE.md#find-resources-by-label)

### Orphaned default-network anchor (2026-12-12)

The label file verifier's private gateway was the only verifier gateway started
without `DOCKAIR_DEFAULT_NETWORK_ANCHOR=0`. With no anchor running, it created
`dockair-anchor-default` with its configuration in
`/tmp/da-labels-…/state/anchor` (created 2026-11-27 18:58 UTC), and the
verifier then deleted that directory. Once the helper had stopped, the everyday
gateway refused to replace it: `dockair status` reported `stopped default
network anchor belongs to a different DockAir store`, so the built-in bridge ran
unanchored. Deleting the stopped helper by hand let the 0.21.0 gateway create
its own from `~/.dockair/anchor` within one reconciliation pass.

The gateway now replaces a helper whose creating store is gone, and the shared
verifier helper defaults private gateways to anchor-off. Fixture tests cover a
stopped orphan (deleted without force and replaced), a running orphan (kept
while another network has a running guest, then force-deleted and replaced),
and a foreign helper whose store still exists (left alone). Both orphan tests
fail without the change. Native replacement by the gateway itself was not
exercised.

```sh
make test FILTER=defaultAnchor
```

## Compose service field support

On November 28, 2026, DockAir Compose and Docker Compose 5.8.0 each passed
the engine-settings verifier on stock Apple Container 1.7.1. The service set
`privileged`, `json-file` logging with `max-size` and `no-new-privileges`. It
also used values that restate DockAir's behavior: `cgroup: private`,
`ipc: private`, `userns_mode: host`, `isolation: default`, `pids_limit: -1`,
`attach: false` and a CPU reservation. The service started, and the guest's
effective capabilities included `CAP_SYS_ADMIN`. Both clients printed the
gateway's warnings that log rotation and `no-new-privileges` are not applied.
Adding `cpu_shares: 512` failed with the CPU shares reason. With DockAir
Compose the running container kept its ID. Both clients removed the project.
The native containers, networks and volumes then matched the inventory taken
before the runs.

Unit tests cover all 94 service fields. For each mapped field, the Engine
request matches Docker Compose 5.8.0's `create.go`. A refused field names its
reason before any project resource exists, and the Docker CLI reaches the same
gateway rules. `make check` passed with 1069 Swift tests.

```sh
python3 examples/compose-migration/verify-engine-settings.py --client dockair --dockair .build/release/dockair
python3 examples/compose-migration/verify-engine-settings.py --client docker --dockair .build/release/dockair
```

[Native verifier](../examples/compose-migration/verify-engine-settings.py) · [Field support](COMPOSE.md#service-field-support)

## Compose upstream project sweep

On November 28, 2026, the release CLI ran `dockair compose up -d --wait` on all
39 docker/awesome-compose projects at 30f4b7f, one at a time, with a 300-second
readiness wait. It then ran Immich, Paperless-ngx, Mattermost and Supabase at
the revisions pinned on November 16, with a 600-second wait and an HTTP probe.
A private gateway used a Docker client configuration holding only the Compose
and Buildx plugins. Each project was removed with `down -v`, and the listing
afterwards checked that none of its containers remained.

Results: 23 awesome-compose projects passed, 5 were refused before creating
resources, and 11 failed in the application or image. The four self-hosting
stacks passed with the setup in
[the results table](COMPOSE.md#dockair-compose-on-upstream-projects-2026-11-28).

The first Immich run used the default 1 GiB VM for its server. During its
geodata import the guest's init log showed each exec step taking seconds, then
nothing after 13:30:15 UTC. Health checks, logs, exec through DockAir or Apple's
CLI, `stop` and forced removal all hung. The next stack's image pull stalled as
well. `container system stop` waited on that VM until its runtime helper was
killed. After `container system start`, the leftover containers and network
were removed and the inventory matched its earlier state, except that the
leftover default-network anchor from an earlier verifier run was now stopped. The rerun with
`mem_limit: 3g` passed.

Two other findings came out of the sweep. Fixed host ports held by another
process now produce an error that names the port (commit 0e30e3b). Builds failed
until the private Docker configuration also linked the Buildx plugin.

## Compose lifecycle hooks and interactive one-offs

On November 28, 2026, Docker Compose 5.8.0 and DockAir Compose each wrote
the same 21 expected hook records on stock Apple Container 1.7.1. The
guest recorded the command order, effective user and group, working
directory and environment for each execution. An unchanged `up` added
no entries. Explicit `stop`, `start` and `restart` kept the same container
ID. A detached one-off ran both of its startup hooks before the CLI returned.

When a migration exited 37, the next hook was skipped and its stderr
identified the failure. A failed drain (41) kept the service running.
Correcting the drain in the Compose file allowed `down` to finish. With
piped input, both clients exposed the hook failure when the workload
succeeded and returned the workload's status 23 when it also failed.
The verifier checked the workload's stdout and stderr separately.

A hooked one-off also read a fresh value on a real terminal, echoed it
and returned the Mac terminal's foreground process group and mode to
their original settings. The old gateway had returned HTTP 400 when a
TTY service's hook requested raw output for a process using pipes. The
same previously failing service completed all 17 expected hook records on
the fixed gateway with Docker Compose. Exec creation selects the guest
terminal, and exec start selects the wire format. Both clients removed
their test resources.
[Native verifier (pass `--foreground`)](../examples/compose-migration/verify-lifecycle-hooks.py) · [Moby exec transport](https://github.com/moby/moby/blob/master/daemon/server/router/container/exec.go)

## Compose service hostname, group access and DNS

On November 28, 2026, DockAir Compose and Docker Compose 5.8.0 each ran
three configurations on stock Apple Container 1.7.1. In the first bridge configuration, PID 1
reported the configured hostname and ran as UID and GID 1000 with the
additional GID 2345. It could read a mode-0640 file owned by root and group
2345 on an ext4 named volume. Changing the hostname and removing
`group_add` recreated the guest. The file kept its contents and ownership,
and the new PID 1 received `EACCES`.

The two built-in bridge configurations selected different in-guest DNS
servers, search domains and resolver options. Each resolver received the
search-qualified query for a fresh name and returned the expected address.
In the third configuration the service used an internal project network
with DockAir's DNS helper and retained its configured search domain and
options. The guest resolved the service name to its inspected IP.
[Native verifier](../examples/compose-migration/verify-service-settings.py)

## Compose service terminals and reattachment

On November 28, 2026, the previous DockAir build rejected a standard
`stdin_open` service at validation. Docker Compose 5.8.0 and the updated
`dockair compose` each started two interactive Alpine replicas and a
separate pipe-based service on stock Apple Container 1.7.1.

Each client attached twice to replica 2, detached using Ctrl-X then Ctrl-Y
and verified a fresh response from the main process each time. The PID 1
counter continued across attachments, all three guest descriptors were
terminals and the other replica received no input. The pipe service kept
its input open between clients with all three descriptors reporting pipes.
A `--no-stdin` client received the writer's fresh replies and its attempted
input never reached the process. A one-off `run -T --rm` inherited the
terminal service configuration, overrode the terminal allocation and
echoed the exact piped bytes. Each client's project completed teardown.
[Reproducible native verifier](../examples/compose-migration/verify-interactive.py)

## VS Code forwards a sibling PostgreSQL service

On November 28, 2026, VS Code 1.148.0 and Dev Containers 0.469.0 opened a
two-service Compose workspace on stock Apple Container 1.7.1. Its
`devcontainer.json` declared `"forwardPorts": ["db:5432"]`. Neither the
workspace nor PostgreSQL published a Docker port. With automatic port
discovery disabled, Mac `psql` 19.0 connected to the editor's
`127.0.0.1:5432` forward, authenticated and committed a fresh row.

After restarting DockAir's gateway, a second Mac connection read the row
and committed another. A Unix-socket connection inside the database
independently verified both commits. The database kept the same cluster,
container ID, IP address and guest boot ID. The same editor saved a second
document and resumed an inspection after 8.29 seconds. The Mac endpoint
refused connections before Code opened it and after Code closed it while
PostgreSQL was still running. [Project settings and reproduction](DEVCONTAINERS.md#forward-postgresql-from-a-sibling-compose-service)

## Official standalone TypeScript Dev Container

On November 28, 2026, Dev Containers CLI 0.89.0 rendered version 5.0.0 of
the official Node.js and TypeScript template and started its unchanged
configuration on stock Apple Container 1.7.1. The non-root `node` user
compiled a TypeScript source with strict checking and passed a Node test
against the emitted JavaScript. The Linux ARM64 guest ran Node 24.16.0 and
TypeScript 6.0.3. [Template and native verifier](../runtime/pod/verify_typescript_template.py)

At the stock 1 GiB limit, VS Code saved the source, but the compiler task
missed the 30-second deadline. During a longer run the compiler had started,
the guest reported about 59 MiB available and its cgroup reported no OOM
kills. That run was interrupted. For the passing editor run, the only
template change was `"runArgs": ["--memory=2g"]` and the verifier allowed
120 seconds per editor task. Docker inspect confirmed 2,147,483,648 bytes.
VS Code 1.148.0 with Dev Containers 0.469.0 saved two
different sources and ran both compiled programs as `node`, UID 1000.
Each produced the expected result in the Mac checkout.

## n8n workflows and private Compose links

On November 28, 2026, Docker Compose 5.8.0 and DockAir Compose each ran the
upstream n8n PostgreSQL project on stock Apple Container 1.7.1. Before the
link implementation, the gateway rejected n8n's container at creation because
its Docker request included `HostConfig.Links`. The new runs kept the
upstream `links: [postgres]`, the database health dependency and both named
volume declarations. They selected the public `docker.io/n8nio/n8n:2.47.4`
image explicitly. Apple's registry client rejected the authentication realm
for the upstream `docker.n8n.io` reference, and a separate anonymous request
returned HTTP 429. The two registry references have not been verified to
serve the same manifest. [Pinned project](https://github.com/n8n-io/n8n-hosting/tree/1f1d7452db790fdec1e6e8e941d4f01f4341e4bd/docker-compose/withPostgres)

For each client, a new owner published a workflow, and a real external
JavaScript runner transformed a random challenge sent to a production
webhook on loopback. After `down` and `up` created three fresh containers,
the saved owner session and workflow version still worked. The runner
answered a second challenge. The encryption key remained the same, and
its configuration file was owned by UID 1000 with mode 0600. The n8n
container resolved both `postgres` and its link alias `postgres-1` to
the database IP. The runner resolved the shared service name and received
a name-not-found error for `postgres-1`. Both projects removed their
containers, networks and volumes. [Native verifier](../examples/compose-migration/verify-n8n.py)

Cache the ARM64 images `docker.io/n8nio/n8n:2.47.4`, `n8nio/runners:2.47.4`
and `postgres:18`. Pass the pinned project's `docker-compose/withPostgres`
directory as `$source`.

```sh
python3 examples/compose-migration/verify-n8n.py --source "$source" --client docker --registry docker-hub
python3 examples/compose-migration/verify-n8n.py --source "$source" --client dockair --registry docker-hub
```

In a separate three-service project, selecting only the subscriber started
its linked provider. Both Compose clients reported the private alias in
`HostConfig.Links` and the endpoint's `Links`. An environment edit replaced
the provider while the unlinked observer kept its original container ID.
Both before and after replacement, the subscriber resolved the private alias
to the current provider and the observer could resolve only the shared name.
To repeat with a cached `python:3.12-alpine` image, run the
[link verifier](../examples/compose-migration/verify-links.py) once with
`--client docker` and once with `--client dockair`.

## Plausible Analytics on stock Apple Container

On November 28, 2026, Docker Compose 5.8.0 and DockAir Compose each ran
Plausible CE 3.2.1, PostgreSQL 16 and ClickHouse 24.12 on stock Apple Container 1.7.1. The test
used the upstream Compose file and its four ClickHouse configuration files,
selected ext4 for the ClickHouse log volume and published the app on loopback.
The log directory belonged to the ClickHouse user. Inside Linux, PID 1 had the
upstream soft and hard open-file limits of 262,144 for ClickHouse and 65,535
for Plausible. [Pinned upstream project](https://github.com/plausible/community-edition/tree/ec6c4da776547516d8f48159ce1a704df4f475ad)

Plausible's readiness endpoint reported healthy PostgreSQL, ClickHouse, site
cache and sessions. The test registered a site in the database, posted a
pageview to `/api/event`, received HTTP 202 and found that exact event in
ClickHouse. After `down` and a second `up`, three fresh containers served the
same site ID and pageview. Final teardown removed all four project volumes.
[Native verifier](../examples/compose-migration/verify-plausible.py)

Cache the three ARM64 image references listed in the upstream Compose file
and pass the path to the pinned checkout.

```sh
python3 examples/compose-migration/verify-plausible.py --client docker --source "$checkout"
python3 examples/compose-migration/verify-plausible.py --client dockair --source "$checkout"
```

In a separate two-generation stock test, Docker Compose and DockAir Compose
both preserved an explicitly empty variable, resolved a developer-shell value
and removed the Python image's `PYTHON_VERSION` default when the Compose file
left that name unset. Docker inspect retained the bare override. The live PID 1
and a fresh exec process both omitted the variable. Changing the soft file
limit from 12,000 to 16,000 replaced the guest. Repeating the unchanged
configuration kept its ID.

The stock guest supplies a Linux `PATH` when a project explicitly unsets it.
Docker inspect retained the bare `PATH` marker, while the guest's
`/proc/1/environ` contained the guest default. Apple's vminitd also sets a
missing `HOME` and a missing `TERM` for TTY processes.
[Pinned guest implementation](https://github.com/apple/containerization/blob/baf212e5a8e432e539beee325050aa26443a154d/vminitd/Sources/VminitdCore/Server%2BGRPC.swift#L2045-L2059)

## Authentik and Linux ownership across two VMs

On November 27, 2026, the stock gateway reproduced the startup failure in
Authentik 2026.8.5. The server and PostgreSQL became healthy. The worker
exited with code 1 and restarted 12 times during the four-minute wait.
Its `chown` on `/data` and `/certs` returned `EPERM`. A separate two-VM
test reproduced the same error on an existing host directory.

With the opt-in ownership-aware guest, Docker Compose 5.8.0 and DockAir's
Compose client each ran two generations of the same three-service stack.
The test used the original release manifest, private generated credentials,
loopback ports and a worker socket override pointing at the test gateway.
All three services became healthy and `/-/health/ready/` returned HTTP 200.
The worker, running commands as UID 1000, created a mode-0600 file on the
shared data bind. A separate server VM read it, the Mac edited it after
`compose down`, and fresh VMs read the edit with Linux ownership and mode intact.
Both projects completed `down --volumes`.
[Pinned Authentik manifest](https://github.com/goauthentik/authentik/blob/version/2026.8.5/lifecycle/container/compose.yml)

The two-VM filesystem check changed the share root and an existing file to
UID 1234 and GID 2345, then read those values in both VMs. A non-root process
created, edited, renamed and hard-linked a real host file. An unauthorized UID
could not write it. A read-only mount could read it and refused writes. The
Mac retained the original UID, GID and mode of the pre-existing paths. During
150 successive full ownership changes, a read-only peer made 293 stat calls
and observed 151 distinct, internally consistent UID/GID pairs. The Mac inode,
owner and mode remained unchanged.

To repeat, load the optional guest and cache the release's Linux/ARM64 images,
`ghcr.io/goauthentik/server:2026.8.5` and `docker.io/library/postgres:16-alpine`.
The verifier checks the SHA-256 of the supplied Compose file before executing it.
[Build the guest](../guest/README.md#linux-ownership-on-shared-mac-directories)

```sh
python3 scripts/verify-authentik-compose.py --client docker --compose-file "$manifest" --init-image "$DOCKAIR_INIT_IMAGE"
python3 scripts/verify-authentik-compose.py --client dockair --compose-file "$manifest" --init-image "$DOCKAIR_INIT_IMAGE"
```

## Custom Compose dependency wait timeout

On November 27, 2026, DockAir Compose and Docker Compose 5.8.0 each ran a
two-service project on stock Apple Container. With `--wait --wait-timeout 1`,
both clients reported that the services missed their readiness deadline. Each
client then resumed its original containers and passed readiness after a file
was created in each guest. A required dependency also timed out during
detached startup and foreground Watch. In both cases its dependent stayed
unstarted. Eight focused Swift tests also passed.
[Compose wait behavior](COMPOSE.md#dockair-compose-cli)

```sh
python3 examples/compose-migration/verify-wait-timeout.py --client dockair
python3 examples/compose-migration/verify-wait-timeout.py --client docker
```

## VS Code inspection during a gateway restart

On November 27, 2026, VS Code 1.148.0 and Dev Containers 0.469.0 reconnected
to a stock Apple Container Compose workspace twice. In the second run, the
extension's own log recorded its first reconnection attempt and an inspection
of the exact workspace container through the standard DockAir reconnect
wrapper. The inspection took 8.271 seconds and spanned 8.003 seconds of
confirmed socket absence. The same Code process and remote extension
activation saved and executed a new Python edit as UID 503. The app and
PostgreSQL kept their original IDs and start times.

The first run instrumented the Docker command path and observed the
missing-socket failures. The second used the normal wrapper. To repeat the
second check, pass the session manifest printed by the first command to the
second command.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --non-root
node examples/devcontainers/verify-ide-api.mjs run "$session" --inspect-reconnect
node examples/devcontainers/verify-ide.mjs cleanup "$session"
```

## Official Go and PostgreSQL Dev Container

On November 27, 2026, the installed Dev Containers CLI opened the upstream
`go-postgres` template at revision `21724ab04e0d7c580070c693f707105e33fc246c`
on a fresh opt-in project. The run used the default Go image option
`1.27-trixie`, the original Compose and Dev Container configuration, and
locally cached ARM64 image inputs. The CLI returned from `up` in 29.13 seconds.
[Pinned upstream template](https://github.com/devcontainers/templates/tree/21724ab04e0d7c580070c693f707105e33fc246c/src/go-postgres)

* Go 1.27.4 compiled and ran a test as the non-root `vscode` user. The test
  wrote a file that the Mac could read from the checkout.
* The compiled Go client committed and read a row through the template's
  `localhost`. PostgreSQL reported the peer as `::1`. On the previous
  supervisor, the same query and credentials worked at `127.0.0.1` and
  failed at `localhost`. Both members lacked `/etc/hosts`.
* Docker inspect showed a healthy database and a successful `pg_isready` log.
  Linux process status showed the requested `SYS_PTRACE` and unconfined
  seccomp settings on the app. The database's capability bounding set
  excluded `SYS_PTRACE`.
* Teardown removed the project's containers, network, volumes and built app tag.

In a second fresh project, VS Code 1.148.0 and Dev Containers 0.469.0 opened
the same template with **Reopen in Container**. The remote editor saved and
executed two versions of a file as UID 1000. The same Go compilation, SQL,
database health and capability checks passed while the editor was connected.
Teardown removed the project and the isolated run's external editor cache.

To repeat the CLI check, supply a local checkout of the upstream templates
that contains the pinned revision and an installed gateway with the pod bundle.

```sh
python3 -B runtime/pod/verify_go_postgres.py --dockair "$prefix/bin/dockair" --template "$templates"
python3 -B runtime/pod/verify_go_postgres.py --dockair "$prefix/bin/dockair" --template "$templates" --editor
```

## Moving PostgreSQL with a shared network namespace

On November 27, 2026, Docker Compose 5.8.0 and the installed DockAir CLI each
moved a PostgreSQL service and its `network_mode: service:db` app between two
existing project networks, then moved them back. Each client used a fresh
four-service project. The previous installed gateway rejected the provider
replacement after Docker Compose had stopped the app.

| Check | Observed on the Mac |
|---|---|
| Scoped update | `up -d --no-deps db` returned a conflict with the app running. Both original containers still served an authenticated query over loopback. |
| Project-wide update | Each `up -d` after the network edit produced a new database VM and new database and app container IDs. The app's inspected namespace owner matched the new database ID. Both processes reported the same Linux boot ID and network namespace. |
| Data and files | The database retained a committed row. The app retained the marker on its separate named volume and wrote a new value to the Mac workspace after each recreation. |
| Database readiness | The app declared `depends_on: db` with `condition: service_healthy`. Docker inspect showed a successful `pg_isready` probe after each move and gateway restart. |
| Network isolation | The peer on the newly attached network reached PostgreSQL by name. The peer on the other network received NXDOMAIN. Both peers kept their original IDs, and the Mac exchanged fresh challenges over the same open TCP connection to one peer. |
| Recovery | Repeating `up` after restarting the gateway preserved the running pair. Docker Compose also completed its `create` phase, then started the correct replacements after a gateway restart. Final teardown removed the project's containers, networks and volumes. |

Both clients ran the SQL workload through `localhost` on the final signed
bundle. In a separate live-membership run, a newly added follower and its
replacement each resolved `localhost` on their own root and read the
committed row. The original app retained its open SQL session.

The stock service DNS, published-port isolation and Compose Watch regressions
each ran once and passed. The postflight matched the original stopped builder,
one network, zero volumes and all 41 image references. The stock API service
returned to its original stopped state.

The final `make check` passed with 1,027 Swift cases reported (165 gated
cases skipped), 182 Node tests and 15 Bun tests. All 58 Python pod tests
passed separately. During the earlier parallel build and VM runs, the
stopped-archive cancellation and upgraded-socket half-close tests exceeded
their timing expectations. Each passed in isolation and in the full rerun.

```sh
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair" --replace-provider docker
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair" --replace-provider dockair
```

## Moving a worker between project networks

On November 27, 2026, both the installed DockAir CLI and Docker Compose
5.8.0 moved a Python HTTP worker from two project networks to a third,
then moved it back. Each client used a fresh opt-in project. Each targeted
`up -d --no-deps worker` gave the worker a new container ID and Linux boot
ID. A second `up` after a gateway restart kept that generation running.
The previous gateway had rejected the first replacement and required a
project teardown. The previous DockAir CLI rejected the `--no-deps` option.

| Check | Observed on the Mac |
|---|---|
| PostgreSQL | The original app kept the same database session and answered a fresh challenge after each change. The database, app and peer kept their container and boot IDs. |
| Dependencies | The worker's dependency had a pending environment edit. Targeting the worker left the running dependency's environment intact. |
| Network access | On the attached network, the service name and new alias resolved to the inspected endpoint and served the volume marker over HTTP. A peer on the disjoint network could neither resolve them nor connect to that IP. Retired aliases disappeared. |
| Network identity | All three bridge IDs and unrelated endpoints persisted. The worker detached from the spare bridge, left it empty and rejoined the same bridge. |
| Host port and storage | The Mac read the original volume marker on the worker's published loopback port in all three generations. Final teardown removed the project containers, networks and volumes. |

On stock Apple Container, a separate cold `dockair compose up -d --no-deps target`
started only the requested Alpine service. A project-wide `up` then added
its dependency and kept the original target ID.

The stock service DNS, published-port isolation and Compose Watch tests each
ran once and passed. Postflight matched the original stopped builder, one
network, zero native volumes and 41 image references. The temporary
installation was removed and the Apple API service returned to its original
stopped state.

The full check passed with 182 Node tests, 15 Bun tests and 1,020 Swift
cases, including 165 gated skips. The Python pod suite passed all 53 tests.
One image-pull streaming test hit its three-second deadline in the first
full test run. It passed in isolation and in the full rerun after the native
workload finished.

```sh
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair" --replace-owner dockair
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair" --replace-owner docker
```

## Delegated workspace binds in a Compose Dev Container

On November 27, the Dev Containers CLI 0.89.0 opened a fresh Compose workspace
on the installed opt-in gateway with a cached Python image. The project
requested a writable `delegated` bind. Docker inspect retained the hint,
and `devcontainer exec` read a fresh host challenge and wrote a second
value back to the checkout. An explicit `consistent` request on the same
mount returned the VirtioFS consistency error during container creation.
Teardown left no project containers, networks or volumes.

Docker Compose 5.8.0 omitted the consistency hint from its legacy bind
request in the first run. With `bind.create_host_path: false` on the
existing workspace, it sent the structured mount, including the hint.

```sh
python3 -B runtime/pod/verify_delegated_workspace.py --dockair "$prefix/bin/dockair"
```

## Adding a host directory during VS Code rebuild

On November 27, 2026, VS Code 1.148.0 with Dev Containers 0.469.0 opened the
official PostgreSQL template on a temporary installation of the opt-in
gateway. The first save ran before the added host directory existed. The
test then created a directory outside the workspace, added a read-only app
bind to the Compose file and edited the app Dockerfile. VS Code issued
`remote-containers.rebuildContainer` and saved the document again in the
rebuilt workspace.

The new Linux app had a different image and Docker ID. UID 1000 read the
host's marker through the new bind. A root write returned `EROFS`. The host
directory's device and inode matched their pre-rebuild values. The original
PostgreSQL container, VM boot ID, postmaster start time and committed row
survived the rebuild. The project and its generated app image were removed
at the end of the test.

```sh
python3 -B runtime/pod/verify-engine-devcontainer.py --dockair "$prefix/bin/dockair" \
  --editor --rebuild --rebuild-bind --template "$DEVCONTAINERS_TEMPLATES"
```

## Adding an independent service to a running project

On November 27, 2026, the previous installed gateway rejected a new
independent service in a running project. With the updated opt-in bundle,
`dockair compose up -d worker` booted a separate Linux VM on the existing
database bridge. The new service exported a fresh read-only host directory
through Python's HTTP server and wrote a marker to its own named volume.

| Check | Observed on the Mac |
|---|---|
| Worker identity | The new VM had a different boot ID. The original database kept its Docker ID, network endpoint and open application SQL connection. |
| Connectivity | The Mac read the marker through the published loopback port. The original app resolved both `worker` and `worker-alias` to the inspected guest IP and read the same marker. The worker connected to `db:5432`. |
| Gateway restart | Container IDs, endpoint addresses, DNS aliases and the published port continued to work. |
| Removal and re-create | Both aliases returned NXDOMAIN, the host listener closed and the endpoint disappeared. A fresh worker read the original volume marker. The original app answered a fresh challenge on the same PostgreSQL backend PID after each change. |

The installed client subsequently completed stop/start, retained database
data across a new project VM and removed its project resources. It invoked
zero build tools. Run the check with the same local image inputs as the
installed PostgreSQL example.

Ordinary Docker Compose 5.8.0 also added an independent Python HTTP service
to one network of its four-service upstream fixture. The web service on that
network reached the new server by service name, alias and direct IP. The
database services on the other network could neither resolve its names nor
connect to its IP. Removing the new service withdrew its names and direct
HTTP access. The original four IDs, six endpoints and two host ports
survived enrollment, removal and a gateway restart.

Stock service DNS, published-port isolation and Compose Watch each ran once
and passed on the final build. `make check` passed with 182 Node tests, 15
Bun tests and 1,012 Swift cases, including 165 runtime-gated skips. The
Python pod suite passed all 49 tests. Postflight matched this run's starting
Apple inventory of one stopped builder, one network, zero native volumes
and 41 image references, including the retained app image from the earlier
1 GiB editor test.

```sh
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair" --live-owner
python3 -B runtime/pod/verify-project-network.py --dockair "$prefix/bin/dockair" --engine --live-owner \
  --compose "$COMPOSE_SOURCE/internal/e2e/fixtures/network-test/compose.yaml"
```

## Changing service membership while PostgreSQL stays online

On November 27, 2026, the previous installed release rejected the Docker
create request for a third service joining `network_mode: service:db`. The
updated opt-in gateway started the new Python service on the running database
VM. The observer authenticated over loopback and read the row committed by
the original app. All three processes shared the network namespace and boot
ID. The observer had its own PID namespace.

A client in the original app kept one PostgreSQL connection open. It answered
fresh challenges with the same backend PID, postmaster start time and row
after each change.

1. Reject an observer that requested a new host directory, then add a mountless observer.
2. Run `up` again, then change the observer's environment and replace its container.
3. Remove the observer and add it again with read-only access to an existing
   workspace bind. A root process in the new container read the challenge and
   received `EROFS` on a write.
4. Restart the gateway, discover the same observer ID and remove it.

After bringing the project up in a fresh VM, the test left an observer
running and deleted its declaration from the YAML. Plain `dockair compose
down --volumes` reported the dependency while the original two containers
kept serving the seeded row. `dockair compose down --remove-orphans --volumes`
then removed the observer, its namespace owner, the app, the project network
and the named volume. Docker inspection confirmed that the observer ID was gone.

The test used a temporary installation and exercised the stock Alpine path
on the default gateway. With the opt-in project selected, the runtime invoked
zero build tools.

The same change exposed a memory limit in the official PostgreSQL Dev Container
template. At 1024 MiB, the guest kernel reported a global out-of-memory kill of
the UID 1000 editor process. The first save and observer SQL query had passed,
but VS Code timed out reading back its second save. A fresh opt-in Engine VM
with the 2048 MiB default reported 2,029,296 KiB in Linux `MemTotal`. VS Code
saved and read back both edits as `vscode`. Between saves, ordinary Docker
Compose added and removed a mountless observer. The observer read the
committed row over loopback, and the database kept its container ID and
postmaster start time. The successful run removed its project and image.
These figures describe configured VM capacity and usable guest memory.

On Docker Compose 5.8.0's four-service network fixture, ordinary `docker
compose create` registered a fifth service on the running Java API's VM and
left its process stopped. After `docker compose start`, it reached the API
on loopback, PostgreSQL by name on one network and the web server on the
other. `docker compose rm` removed it. The four original container IDs,
network endpoints and published ports survived the change and a gateway
restart. The final `down --volumes` removed the project.

The stock service DNS, published-port isolation and Compose Watch checks each
ran once and passed. `make check` passed with 182 Node tests, 15 Bun tests and
1,009 Swift cases, including 165 skipped by their runtime gates. The separate
Python pod suite passed all 43 tests. At postflight, the 40 original Apple
image references matched their baseline. One additional app tag belonged to
the failed 1 GiB editor fixture, so the inventory check reported `images +1`.

```sh
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair" --live-follower
python3 -B runtime/pod/verify-project-network.py --dockair "$prefix/bin/dockair" \
  --engine --live-follower --compose "$COMPOSE_SOURCE/internal/e2e/fixtures/network-test/compose.yaml"
python3 -B runtime/pod/verify-engine-devcontainer.py --dockair "$prefix/bin/dockair" \
  --editor --live-follower --template "$DEVCONTAINERS_TEMPLATES"
```

## Installed Compose and Dev Containers on the Mac

On November 27, 2026, a release build and its optional pod bundle were installed
in a private prefix. The client ran from a separate project directory through
the installer's public symlink. The selected gateway ran from the resolved
versioned executable. Neither used a source host override.

| Developer workflow | Observed result |
| --- | --- |
| Default installed gateway | `docker run --rm --network none` ran cached Alpine on stock Apple Container and returned the expected output. |
| Installed `dockair compose`, Python and PostgreSQL | The two services shared a boot ID and network namespace and had separate PID namespaces. The app connected over loopback and committed a row. A second `up -d` preserved both IDs. Stop/start preserved the row and both IDs. A new VM after `down` read the row from the retained volume. The last `down --volumes` removed the project's containers, network and volume. Build-tool traps recorded zero Swift, Go, or Xcode driver invocations. |
| Installed `dockair compose`, upstream four-service network fixture | The custom client created and removed Docker Compose 5.8.0's unchanged project. Docker independently reported four services, four networks, six endpoints and two published ports. Both HTTP routes returned a database word. The guest probes verified DNS and TCP isolation across disjoint networks and shared loopback for MariaDB and PostgreSQL. Container IDs, endpoints and host ports survived a gateway restart. |
| Installed gateway, VS Code and the official PostgreSQL template | VS Code 1.148.0 and Dev Containers 0.469.0 reopened a clean checkout using the installed helper. The app image was absent at startup. The `vscode` user saved two edits with UID 1000 and queried PostgreSQL over loopback. The test verified the external editor cache after project teardown. |

After an app environment edit, `dockair compose up -d app` replaced the Python
container. Its new process saw the edited value. PostgreSQL kept its original
container ID, VM boot ID, postmaster start time and committed row.

On stock Apple Container, the service DNS, published-port isolation and Compose
Watch tests each executed once and passed. The Watch check also verified that
file synchronization recovered after a gateway restart. The final Apple SDK
inventory matched the baseline of one stopped builder, one network, zero
native volumes and 40 image references. The temporary installation was
removed and Apple Container returned to its original stopped state.
The final `make check` passed. Node ran 182 tests and Bun ran 15. The Swift
runner reported 1,004 cases, including 165 skipped by their runtime gates.
The separate Python pod suite passed all 37 tests.

To reproduce with a temporary prefix on a provisioned Mac, prepare the bundle
and install it with the commands below. The Python/PostgreSQL check needs the
local ARM64 Alpine, Python and PostgreSQL images specified in the verifier.
The other two verifiers take the pinned upstream inputs described in their
respective sections below.

```sh
make pod-bundle
prefix=$(mktemp -d /private/tmp/dockair-install.XXXXXXXX)
./install.sh --binary "$PWD/bin/dockair" --with-pod --non-interactive --prefix "$prefix"
python3 -B runtime/pod/verify-installed-compose.py --dockair "$prefix/bin/dockair"
python3 -B runtime/pod/verify-project-network.py --installed-compose --dockair "$prefix/bin/dockair" \
  --compose "$COMPOSE_SOURCE/internal/e2e/fixtures/network-test/compose.yaml"
python3 -B runtime/pod/verify-engine-devcontainer.py --dockair "$prefix/bin/dockair" \
  --editor --template "$DEVCONTAINERS_TEMPLATES"
./install.sh --uninstall --non-interactive --prefix "$prefix"
```

## Cross-build Docker Compose's 32-bit Alpine fixture

On November 27, 2026, the stock ARM64 builder ran `dockair compose build`
with Docker Compose v5.8.0's unchanged `compose-service-platform-and-no-build-platforms.yaml`
and Dockerfile. The project specifies `platform: linux/386` on its service.
BuildKit ran the first stage on ARM64 and loaded the 32-bit target into
Apple's image store. Ordinary `docker image inspect` reported `linux/386`.
`docker image ls build-test-platform:test` found the same image ID by its
short tag, and `docker image history` included the Dockerfile's copy of `/log`.

`docker image save` exported the inspected root digest. The native check
hashed the manifest, configuration and layer blobs and read two files from
the saved image. Alpine's `/bin/busybox` was a little-endian 32-bit x86
ELF. The build-stage `/log` contained
`I am building for linux/386, running on linux/arm64`.
The manifest digest was `sha256:e9ec43a0e481e39b04dd29417ec70726a361922b10971ddde392081614ef1098`.
Both `dockair compose up --no-build` and stock `docker create --pull=never`
rejected execution. The test removed its tag and restored the starting SDK
inventory, including the stopped builder.

The existing Compose two-platform native check also built one tagged image
index, then executed its ARM64 and AMD64 services on the stock runtime.

With the managed Apple builder configured and the fixture tag
`build-test-platform:test` unused, set `COMPOSE_SOURCE` to the v5.8.0
checkout. The test checks the two source files against pinned SHA-256 sums.

```sh
DOCKAIR_TEST_COMPOSE_386_FIXTURE="$COMPOSE_SOURCE/internal/e2e/fixtures/build-test/platforms" \
  make test-native FILTER=nativeComposeBuildsTheUpstream386ArtifactOnARM64
```

[Upstream Dockerfile and Compose fixtures](https://github.com/docker/compose/tree/v5.8.0/internal/e2e/fixtures/build-test/platforms) · [Archive verifier](../scripts/verify-compose-386-image.py)

## Rebuild the app while PostgreSQL keeps serving

On November 27, 2026, Docker Compose 5.8.0 recreated the Python app in the
opt-in project twice using `up -d --no-deps --force-recreate app`. Each
replacement had a fresh Docker ID, applied the new environment value and
started from a clean writable root. The old container ID disappeared.
PostgreSQL kept its Docker ID, VM boot ID and process start time throughout
both replacements. A client running independently in the database container
read the committed row 27 times during the first replacement and 29 times
during the second. A repeat run recorded 28 successful samples per
replacement and checked the external mount after each change. The app
read a marker written by PostgreSQL, and writes as root returned `EROFS`.

The same run verified that a previously created container started from its
pinned image after a tag moved. The external volume retained its data and
read-only protection for the app across a fresh VM. The final teardown
removed both private image pins and the project-owned data volume.

```sh
python3 runtime/pod/verify-engine-compose.py --retag --external-volume --recreate-app
```

Gateway tests also exercised cancellation of a staged replacement and a
gateway restart after the host installed the replacement but lost its reply.
The retry selected the same new ID and started its process.
[Lifecycle tests](../Tests/DockAirCoreTests/EnginePodLifecycleTests.swift)

VS Code 1.148.0 and Dev Containers 0.469.0 opened the pinned official
PostgreSQL template, then ran `remote-containers.rebuildContainer` after a
Dockerfile edit. The app container and image IDs changed. The database
container, VM boot ID and PostgreSQL start time stayed the same. The new
app read the original committed row over loopback. A fresh editor session
saved the document and ran a task as the non-root `vscode` user. A second
run added a fresh `ENV` value to the Dockerfile and read the exact value
from the rebuilt app through `docker exec`.

```sh
python3 runtime/pod/verify-engine-devcontainer.py --editor --rebuild --template "$DEVCONTAINERS_TEMPLATES"
```

After both client checks, the stock gateway passed its native Compose DNS,
published-port isolation and Compose Watch tests. Each named test ran once.
The final Apple SDK inventory matched preflight, with one stopped builder,
one network, zero native volumes and 40 image references. The Apple
Container service was returned to its original stopped state.

## Cold starts through Docker Compose and Dev Containers

On November 23, 2026, three native startup scenarios began with an empty project on a
separate DockAir gateway. Each gateway selected one Compose project with
`DOCKAIR_ENGINE_POD_PROJECT`. Docker Compose 5.8.0 and Dev Containers CLI
0.89.0 issued the Engine requests. In the stock control, Compose created the
database and rejected the Python service at `network_mode: service:db`.
`docker compose down --volumes` cleaned up that partial create.

| Entry point | Native result |
| --- | --- |
| `docker compose up --pull never -d` on Compose 5.8.0's unchanged `internal/e2e/fixtures/network-test/compose.yaml` | The four original ARM64 images ran on three VMs. Docker reported four project networks, six IPv4 endpoints and two published TCP ports. Both the web route `/words/noun` and the direct API route `/noun` returned `bicycle`. MariaDB reached PostgreSQL over loopback and the API over the common bridge. It could neither resolve nor connect to the web server on its disjoint bridge. IDs, addresses and ports survived a gateway restart. The second project's conflicting network name was rejected, and Compose removed the first project and its listeners. |
| `docker compose create --pull never`, then `docker compose up -d` on the repository's Python/PostgreSQL pair | Docker reported both containers as created while a workspace startup marker was absent. Starting the pair produced the marker once and the app issued authenticated PostgreSQL queries through loopback. Stop/start and a gateway restart preserved Docker IDs. After down/up, the pair had new IDs and a new VM. A row committed on the previous VM remained in the named volume. The final `down --volumes` removed the volume disk. |
| `devcontainer up --workspace-folder …` on the official PostgreSQL template | The CLI created the editor and database from an empty project. The two upstream configuration files stayed byte-identical and the Dockerfile used its template default. Workspace labels found the returned editor ID, `vscode` edited the workspace as a non-root user, and PostgreSQL returned `127.0.0.1` as the client's address. An inserted row was read back. `docker compose down -v` removed project containers, networks and volumes. |

A separate cold VS Code acceptance used the same unchanged template revision
and cached PostgreSQL manifest. VS Code **1.148.0** with Dev Containers
**0.469.0** invoked `remote-containers.reopenInContainer` from the local
checkout. The extension performed the first `up` with the app image tag
absent beforehand. The editor saved the same document twice and ran both
versions as `vscode` (UID 1000). Independently authenticated PostgreSQL
queries succeeded over loopback. The extension-created external `vscode`
cache and its marker survived `docker compose down -v`. The test then removed
that private cache. Before external volume support, the same cold open failed
with `No such project volume: vscode`. A later run also rebuilt the app while
the database kept serving. [Editor setup](DEVCONTAINERS.md#open-the-local-checkout-in-vs-code) · [Live rebuild](#rebuild-the-app-while-postgresql-keeps-serving)

The four-service Compose file had SHA-256
`197558e35d12a96cadaa36048f31a862ffdefe85dcc455ece3b91de11445f432`.
The Dev Containers template revision was
`21724ab04e0d7c580070c693f707105e33fc246c`. Its Compose file had SHA-256
`7bd74fb4c472aa2f2d6252cf6d324784536631b6cc5d7d6a97df358171fd04e0`
and its `devcontainer.json` had SHA-256
`b83d63457775b36421cf8b6425922a6a33f11203fadba69228566e9c934b8051`.
[Upstream template](https://github.com/devcontainers/templates/tree/21724ab04e0d7c580070c693f707105e33fc246c/src/postgres)

Run the verifiers from the repository root with stock Apple Container running,
the signed DockAir binary, local ARM64 images and the pod build prerequisites.
The third check also needs a working Buildx setup, the Dev Containers CLI
installed under `examples/devcontainers` (or its JS entry point via
`--cli`), the pinned template checkout and a locally cached `postgres:latest`.
Each verifier opens its own gateway and supplies its own project name.

```sh
python3 runtime/pod/verify-project-network.py --engine \
  --compose "$COMPOSE_SOURCE/internal/e2e/fixtures/network-test/compose.yaml"
python3 runtime/pod/verify-engine-compose.py
python3 runtime/pod/verify-engine-devcontainer.py --template "$DEVCONTAINERS_TEMPLATES"
python3 runtime/pod/verify-engine-devcontainer.py --editor --template "$DEVCONTAINERS_TEMPLATES"
```

In a second native run of the pair, `docker compose create` selected a
test-owned tag pointing to Python. The verifier moved that tag to Alpine
3.22 and issued `docker compose start` for the existing IDs. Docker inspect
kept the original image ID and the app executed **Python 3.12.16**.
Loopback SQL, stop/start and gateway restart passed. A fresh VM read the
retained database row. The final `down --volumes` removed the private
image pins, VM disks and volume disk. To repeat this case, also cache
`alpine:3.22` and run `python3 runtime/pod/verify-engine-compose.py --retag`.

With `--retag --external-volume`, Docker Compose also attached one existing
directory volume to PostgreSQL read-write and to the app read-only. PostgreSQL
wrote a marker that the app read. A write from the app as Linux root returned
`EROFS`. Docker rejected removal of the attached volume. After gateway restart
and project teardown, a fresh VM read the original marker and both access
modes worked again. The external volume kept the second marker through
`down --volumes`, which removed the project-owned database disk. The verifier
then removed its external volume by name.

A focused lifecycle test also injected an image-release failure, reopened
the gateway state and verified that recreating the service released the old
pin. [Lifecycle tests](../Tests/DockAirCoreTests/EnginePodLifecycleTests.swift) · [Gateway setup and scope](COMPOSE.md#start-a-shared-network-namespace-with-docker-compose)

## Transitive Dev Container Features from an OCI registry

The installed Dev Containers CLI 0.89.0 published three Features to a
disposable authenticated HTTPS registry on this Mac. The workspace declared
only the consumer by tag. Its manifest pinned the intermediate Feature by
digest, which in turn pinned the producer. After publication, the registry
observed authenticated downloads of all three installer layers. The CLI's
lockfile recorded the expected dependency edges and manifest digests.

The stock Apple builder ran the installers against the cached Alpine 3.22
Dev Containers base with build networking disabled. In the resulting ARM64
workspace, `devcontainer exec` ran as UID 1000 and read the fresh producer
token with both downstream installers' suffixes. It also read the recorded
sequence `producer → intermediate → consumer`. The native run passed in
15.31 s and restored the starting container, network, volume and image
inventory, including the builder's stopped state. The test's TLS trust and
credentials apply only to its private processes.
[Reproduce the Feature check](DEVCONTAINERS.md#install-transitive-features-from-an-oci-registry)

The installed VS Code 1.148.0 client and Dev Containers extension 0.469.0
also opened a fresh checkout through `remote-containers.reopenInContainer`.
The extension's first `up` fetched all three private Feature layers and
locked their manifest digests. Two saved editor tasks ran as UID 1000 in
the resulting workspace. Each checked the fresh producer token after both
downstream transformations and the recorded installation order. The native
run passed in 140.114 seconds and restored the original SDK inventory.
[Installed editor verification](DEVCONTAINERS.md#open-the-feature-workspace-in-vs-code)

## Four-service Compose project networking

On November 23, the signed DockAir CLI ran Docker Compose 5.8.0's unchanged
`internal/e2e/fixtures/network-test/compose.yaml` on Apple Silicon. All four
original Linux/ARM64 images ran. Linux boot IDs identified three VMs.
MariaDB shared PostgreSQL's network namespace and reached PostgreSQL through
loopback. The three services that requested `init: true` ran under `/.cz-init`.

Docker Compose listed the four running services. Docker network inspection
reported the four named networks and six endpoints. DNS returned the peer
address on the caller's shared network. From MariaDB, the Java API answered
on its database-side address. The web service was unreachable there both
by name and by its actual IPv4 address. Through the Mac's published ports,
both the web route `/words/noun` and the API route `/noun` returned a JSON
word. A second project using the fixture's same explicit network names
failed before it created any containers, and the first project kept serving.
The service IDs, addresses, network IDs and port bindings survived
a gateway restart. After `pod down --volumes`, Compose listed no members,
the four networks disappeared and both TCP listeners closed.

Run the verifier with stock Apple Container started, the original ARM64
images and vminit snapshot in its store, and a local Compose 5.8.0 checkout.
The verifier checks the fixture checksum and prints the image manifest
digests, assigned ports and results. The pod command owns startup and
teardown. The unmodified Docker CLI performs discovery, inspection and exec.

```sh
python3 runtime/pod/verify-project-network.py \
  --compose "$COMPOSE_SOURCE/internal/e2e/fixtures/network-test/compose.yaml"
```

[Project networking commands and prerequisites](../runtime/pod/README.md#project-networking)

With the final build on stock Apple Container, the service DNS regression
passed in 60.60 s, published-port survival in 8.35 s and Compose Watch in
36.09 s.

## Attach VS Code to a running Compose pod

On November 23 a private DockAir gateway exposed a Swift 6.3 Noble editor and
PostgreSQL 17.6 Alpine from one opt-in pod. Docker listed and inspected both
members. Docker Compose 5.8 found the editor by service name using the actual
service hash from `docker compose config --hash`. Docker exec round-tripped
2,097,152 binary bytes, kept stderr separate and returned guest exit code 37.
An exec as UID 65534 used the requested working directory and environment, and
a TTY exec observed a real terminal. Docker logs returned the last stderr line.

The Dev Containers CLI discovered the editor from its workspace labels.
`devcontainer up --expect-existing-container` returned the running pod's
original Docker ID and executed the configured `postStartCommand` in its bind
mount. `devcontainer exec` applied `workspaceFolder` and `remoteEnv`
and wrote a file back to the Mac. VS Code
1.147.0 with Dev Containers 0.469.0 then attached through its
**Attach to Running Container** flow. Its document API saved two edits in
`/workspace`. A fresh challenge in the second edit matched the Mac file.
After restarting just the gateway, Docker resolved the same container ID and
read the saved workspace file. Pod teardown removed both IDs.

Use a running stock Apple Container service with the local ARM64 snapshots for
`swift:6.3-noble` and `postgres:17.6-alpine`, a built DockAir CLI, and the
Dev Containers CLI installed under `examples/devcontainers`. The editor option
opens a disposable VS Code profile. Select **Got It** on its attachment prompt
for this locally generated test workspace.

```sh
python3 runtime/pod/verify-gateway.py --editor
```

[Pod lifecycle and Docker client commands](../examples/compose-pod/README.md)

## First pod start from a local image

A Docker API image load imported a fresh ARM64 Python image whose final
filesystem layer and environment each contained a new marker. After the
load the Apple store contained the OCI manifest and layers and had no
snapshot for that manifest. Ordinary `dockair compose pod up` unpacked the
image through the stock Apple service and started the editor and PostgreSQL.
The editor read both markers and queried the database over `127.0.0.1`,
returning 42. Cleanup removed the generated tag and snapshot and restored
the starting container, network, volume, image and snapshot inventories.

```sh
python3 runtime/pod/verify-first-up.py
```

## Upgrade PostgreSQL while editing in VS Code

On November 23 the signed CLI started a two-service pod with
`dockair compose pod up --live-replacement`. VS Code attached to the Swift
editor and saved a document. From the editor, a SQL client authenticated
to PostgreSQL 17.6 over loopback and committed a unique row to a named
volume. After the Compose image changed, a second `dockair compose pod up`
started PostgreSQL 17.12. Its executable checksum and Docker ID changed.
The editor kept its PID namespace, PID 1 start time and VM boot ID. An
already-open interactive command in that editor still exchanged messages.

The PostgreSQL cluster identifier, the host volume inode and the saved row
all matched. A repeated `up` kept the new provider ID. A subsequent update
with a missing entrypoint failed and restored the running 17.12 provider
under that same ID. VS Code then saved a fresh challenge into the original
open document and the Mac read it back. Restarting the gateway preserved
the editor ID. Teardown removed the pod from Docker's inventory.

To run this check, also prepare the local ARM64 snapshot for
`postgres:17-alpine` at a later 17.x version than `postgres:17.6-alpine`.
The SQL test client uses Go and the version of lib/pq pinned in the fixture.

```sh
python3 runtime/pod/verify-gateway.py --editor --live-replacement
```

[How to enable live replacement](../runtime/pod/README.md)

The November 23 stock regression run passed service DNS in 59.71 s,
published-port survival in 7.76 s and Compose Watch in 39.16 s. Each case
ran once. After the pod, image and networking checks, the stock inventory
matched its original stopped builder, one network, zero volumes and 40
image references. The Apple Container service returned to its stopped state.
The final repository check passed 813 Swift tests, 179 Node tests and 15
Bun tests, with 162 gated Swift tests skipped. All 14 Python pod-host
regressions passed. The Swift suite includes a regression for releasing a
socket alias directory lock as soon as an install or removal finishes.

## PostgreSQL restart in a running Compose pod

The signed `dockair compose pod` CLI started Python 3.12 Alpine and PostgreSQL
17.6 Alpine in a single VM on Apple Silicon. They shared a boot ID and network
namespace and had separate PID namespaces and mount namespaces. Python
authenticated over loopback. PostgreSQL rejected an incorrect password
with SQLSTATE `28P01`. The editor exchanged files with the Mac in both
directions, and noninteractive exec preserved binary output and exit code 37.

Sending SIGQUIT to the database's PID 1 triggered one automatic restart.
The editor kept its original process, the database kept its writable root,
and the committed row remained readable. A full pod down and up created a
new VM and recovered the row from the named volume. A final
`down --volumes` removed that volume. This exercises the explicit pod CLI.
The stock Docker gateway continues to use the standard Apple runtime.

```sh
python3 runtime/pod/verify-compose.py
```

[Example and prerequisites](../examples/compose-pod/README.md)

After the pod checks, the stock runtime passed service DNS (58.014 s),
published-port survival across another network's lifecycle (8.055 s),
and Compose Watch with gateway recovery (35.392 s). Each selected test
ran exactly once. Postflight found the original stopped builder, one network,
zero volumes and 40 image references. The Apple Container service was then
stopped and its launch service was confirmed unloaded.

`make check` passed 809 Swift tests, 179 Node tests and 15 Bun tests.
The offline Swift run skipped 162 gated tests. The three Python pod-host
tests also passed.

## Named builders and Dev Container workspaces

On stock Apple Container 1.7.1 the signed `dockair compose` CLI selected two
independent BuildKit workers by name. The direct build and a linked Bake
build on the selected worker saw the same worker identity and cached UUID.
The second worker built an ordinary image and refused three requests for
entitlements it had disabled. The CLI flag took precedence over
`BUILDX_BUILDER`. The native test passed in 33.052 seconds. Across 40 files
from Docker Compose 5.8.0, the upstream CLI normalized 37, and DockAir's
full project validator accepted 34 of those. [Corpus and builder semantics](COMPOSE.md#coverage-of-upstream-compose-projects)

The unchanged `build-test/privileged` and `build-test/entitlements` projects
from that checkout each built from scratch on their own named Apple worker.
The Dockerfile printed an effective capability mask of `000001ffffffffff`,
including `CAP_SYS_ADMIN`. Both resulting Alpine 3.24.4 images ran through
the gateway with the ordinary runtime mask `00000000a80425fb`. Teardown
restored the original inventory.

Binding a workspace and one of its files separately passed all four
read-only and read-write combinations in both mount orders. The Dev
Containers CLI then opened a read-only checkout with a writable child file.
The guest changed the declared file, and writes to its sibling failed.
The mount behavior survived restart. The test passed in 31.089 seconds.
The broader workspace regression also passed in 43.602 seconds. Its twelve
host atomic-replace and rename observations took 0.861–1.229 seconds to
reach the guest. Workflows that require immediate visibility still need a
Linux-volume checkout.
[Workspace examples](DEVCONTAINERS.md#workspace-consistency-on-stock-apple-container)

The official Docker-outside-of-Docker Feature 1.10.3 ran on the Swift
Ubuntu Noble image. From the workspace, Linux Docker CLI 29.10.0 used the
fixture's forwarded DockAir socket to create a separate Alpine container,
run a job on a host bind, inspect its zero exit status and remove it. Both
the Mac and the Dev Container read the job's output. The tagged Feature
image and the native runtime inventory were restored. The test passed in
41.096 seconds.

```sh
DOCKAIR_TEST_COMPOSE_BUILD_ENTITLEMENTS=1 make test-native FILTER=nativeDockAirComposeSelectsBuilderAndEnforcesEntitlements
DOCKAIR_TEST_WORKSPACE_BINDS=1 make test-native FILTER=nativeDevContainersWorkspaceAndFileBinds
DOCKAIR_TEST_DEVCONTAINERS_OUTSIDE_DOCKER=1 make test-native FILTER=nativeDevContainersOutsideDocker
```

## Shared loopback in an opt-in VZ pod

On the same Mac, Apple's Containerization 0.54.0 SDK booted two predeclared
Python containers in one `LinuxPod`. Each had its own writable ext4 clone.
The client read a fresh challenge from the server over HTTP and exchanged
a second challenge over UDP on `127.0.0.1`. Both reported the same boot ID
and network namespace, different PID and mount namespaces, and could read
only their own root-file markers. The experiment used the stock guest init
and kernel with no NIC or host directory mounts. The client completed both
protocol checks 715 ms after pod creation began. A fresh run with the
standalone verifier built from the repository completed them in 724 ms.
Both runs shut down the pod and removed all three private disk clones.

This probe exercises the SDK directly. DockAir's stock runtime creates one
VM per container. In the opt-in pod, the gateway presents the members as
distinct Docker containers and rediscovers them after a gateway restart.
The optional live-replacement mode stages a new provider root over VirtioFS
and attaches it as a guest loop device. [Run the pod verification](../runtime/pod/README.md)

## Building the official Python and PostgreSQL Dev Container image

DockAir built the app from the published Dev Containers `postgres` template
3.0.2 with `dockair compose build --builder WORKER`, with no service name.
The Compose file matched upstream byte for byte. The Dockerfile used the
template's default `3.15-trixie` substitution. The loaded image ran Python
3.15.2, returned 42 from a SQLite query and retained `PYTHONUNBUFFERED=1`.
The build created no service containers, networks or volumes. On the stock
runtime, `up` rejected the template's shared service network namespace
before allocating resources.
[Upstream template at the verified revision](https://github.com/devcontainers/templates/tree/21724ab04e0d7c580070c693f707105e33fc246c/src/postgres)

A subsequent native run started the full template through the explicit
`dockair compose pod up` command. The Compose file retained its original
SHA-256, `7bd74fb4c472aa2f2d6252cf6d324784536631b6cc5d7d6a97df358171fd04e0`.
The app ran Python 3.15.2 and connected as `postgres` to PostgreSQL 19.0
at `127.0.0.1`. Edits crossed the upstream `/workspaces` bind in both
directions. A second pod generation reopened the same ext4 volume and read
the committed row. `down --volumes` removed the volume, and the final
Apple Container inventory matched the starting inventory. In a later run,
Dev Containers CLI 0.89.0 discovered the editor from the unchanged upstream
workspace configuration. Ordinary `devcontainer up --workspace-folder .`
returned the prestarted editor's original ID. `devcontainer exec` used
`/workspaces/project` as the `vscode` user, wrote a file to the Mac and
committed and retrieved a PostgreSQL row. Both commands used the workspace
path alone.
[Opt-in pod commands](../examples/compose-pod/README.md)

A second native build used a profile-hidden dependency for its base image.
The named and unscoped builds reused the same cached step. Editing the
producer changed both image IDs and the value printed by its child.
The test passed in 21.417 seconds and restored all 40 native image references.
[Build selection and profile behavior](COMPOSE.md#build-an-image-from-a-sibling-service)

The final SDK inventory matched the starting state across the named builds,
Dev Container workflows and pod experiments. It contained one stopped
builder, one network, zero volumes and 40 image references. The Apple
Container service returned to its original stopped state.

## Compose internal networking on the stock Mac

The internal networking test ran three services on stock Apple Container
1.7.1. The private-only guest and a dual-homed peer exchanged HTTP responses
by service alias. The private-only guest timed out against a healthy endpoint
on the routed subnet and against the same public Docker Hub address that the
dual-homed peer reached on TCP 443. Apple reported the private network as
`hostOnly` and the routed network as `nat`. The Mac fetched the dual-homed
service through its published loopback port. The private-only service had
no effective port mapping or Apple port forward.

The first run exposed a DNS selection error. The dual-homed service had
selected a helper attached only to the private network. After the fix, the
guest used the routed helper and received eight IPv4 answers for the
registry. The private-only guest's helper returned SERVFAIL with zero answers
for both the registry and a fresh unknown name. The complete check took
52.110 seconds. In the upstream Compose bridge project, one-off jobs from
both service definitions read their declared config or secret from the
expected path. [Run the isolation check](COMPOSE.md#internal-networks) · [Resolver selection](SERVICE_DNS.md)

Gateway priority, multi-network service DNS, and DNS plus published ports
on the default bridge passed their native regressions. Postflight matched
the original container, network, volume and image inventory, and the Mac's
Apple Container service returned to its original stopped state.
`make check` passed 805 Swift, 179 Node and 15 Bun tests. The offline
Swift run skipped 159 gated tests. An earlier run exceeded the two-second
wall-clock assertion in the BuildKit solve-order test. The complete rerun
passed with the same assertion.

## Upstream Compose builds and host-backed named volumes

On stock Apple Container 1.7.1, the signed CLI built the child from Docker
Compose 5.8.0's `build-dependencies` project. Running the child printed the
file inherited from its producer. After the local tags were removed and the
file was edited in the checkout, another build produced a different image
digest and the child printed the new text. Both builds used the local
managed builder.

The upstream Watch fixture built its inline Alpine Dockerfile. An edit under
`./data` reached the running container at `/app/data`. The container ID and
start time stayed the same. In the upstream nginx fixture, data written to the
named bind volume was visible in both directions and survived `down --volumes`.
A separate Redis and read-only backup pair shared a host directory and
retained its database file after teardown.

The upstream SSH fixture built with its own sample identity and compared
the forwarded public key with the one in the checkout. In the upstream
`attach-restart` fixture the failing Alpine process printed exactly three
lines, exhausted its two retries and returned status 1. This check used
detached startup, inspect, logs and wait.

A signed CLI test passed a Dockerfile on stdin with its original whitespace
and dollar signs, read files from its regular context, and rejected a
`COPY` blocked by `.dockerignore` while the running service remained
available. The native SSH test required a named grant, built with a disposable
SSH agent, and verified the resulting Ed25519 signature on the Mac.
[Compose coverage and examples](COMPOSE.md#coverage-of-upstream-compose-projects) · [Host-backed volumes](LINUX_VOLUMES.md#automatic-backing-for-named-volumes)

The sibling regression also verified cache reuse. An unchanged producer
step returned the same generated UUID while both image digests changed
and the child returned the updated file. Separate native checks passed for
DNS and a published port on the default bridge, Watch rebuild, file secrets,
cross-worker cache transfer and per-platform SBOMs. The run restored the
starting inventory of one stopped builder, one network, zero volumes and
40 image references. The offline `make check` passed 799 Swift, 179 Node
and 15 Bun tests. The 158 gated Swift tests were skipped in that offline run.

## Upstream lib/pq against PostgreSQL 18

The signed DockAir CLI started the `pg18` service from lib/pq v1.12.3's
original Compose file on stock Apple Container 1.7.1. The release's SQL
and TLS setup ran with its declared `postgres:18` image and loopback port
5432. Go built Linux ARM64 test binaries on the Mac and ran them as the
`postgres` user inside the database guest. The TLS hostname aliases existed
only in that disposable guest.

All six test-bearing packages passed, including 157 top-level tests and
examples and 812 subtests. None skipped. Changing a disposable copy of
`TestSimpleQuery` to select 42 made its original expectation of 1 fail.
Restoring the original source made the test pass on the same database
boot. The documented one-command verifier reproduced the full run, the
intentional failure and recovery, and restored its starting inventory.
[Repeat the lib/pq qualification](../examples/upstream-libpq/README.md)

## Compose cache transfer between independent workers

The signed `dockair compose build` used `build.cache_from` to import a
local OCI cache from an isolated Apple worker. Running the resulting
image returned the same UUID the other worker had generated in its
Dockerfile. For a new input, the managed builder generated another UUID
and exported it with `build.cache_to`. The separate worker recovered
that UUID from the exported cache. Its `--no-cache` build generated a
third UUID. The stock native check took 14.050 seconds and restored the
original builder state and 40 native image references. [Native cache test](../Tests/DockAirCoreTests/NativeComposeBuildCacheTests.swift)

A separate signed Compose check stopped and resumed a service that used
`stop_signal: SIGUSR1` and `stop_grace_period: 3.75s`. Docker inspect
reported the requested signal and a three-second timeout. The handler
finished a delayed write during shutdown. The restored container read
it back, and its dependency kept its boot ID through the targeted stop.
With `init: true`, the dependency ran Apple's `/.cz-init` as PID 1 and
its `sleep 300` workload as a direct child. The service with `init: false`
ran its shell as PID 1. The final 10.922-second check restored the starting
container, network, volumes and all 40 native image references, and the
Apple service returned to its original stopped state. [Stop and resume a service](COMPOSE.md#stop-and-resume-services)

## Build a named Compose service for ARM64 and AMD64

The signed `dockair compose build app` built the requested service while an
unselected sibling named a missing Dockerfile. Both platforms loaded under
one local tag. The test exported the tag with `docker image save`, hashed
the saved descriptors and checked each platform's software bill of materials
against the package actually installed in its filesystem. Syft 1.51.0 listed
the corresponding npm package at version 1.2.3 on both architectures.
Each maximum-level provenance statement named the correct runnable manifest
and contained three build steps. The check took 10.451 seconds and restored
the stopped builder and original image references. [Native verifier](../Tests/DockAirCoreTests/NativeDockerDriverSBOMTests.swift)

## Compose rebuilds with updated provenance

Four signed `dockair compose up --build` runs on stock Apple Container
exercised a running ARM64 service. Switching from minimum to maximum
provenance changed both the installed image index and the
provenance statement digest. The runnable manifest and Linux boot ID
stayed the same. A second maximum-provenance build also preserved the live
container. After editing a file copied into the image, the next build
installed a different runnable manifest and replaced the guest. The new
guest returned the edited bytes through `docker exec`. The test read each provenance statement
from the native content store, checked its subject and restored the
original inventory. The four builds took 20.508 seconds together.
[Native rebuild check](../Tests/DockAirCoreTests/NativeComposeAttestedRebuildTests.swift)

## Linux capabilities in a Compose service

The signed DockAir CLI and Docker Compose 5.8.0 both applied the two
capability drops used in the SwiftNIO SSL checkout. In the stock Linux guest,
the workload's effective, permitted and bounding masks changed from
`a80425fb` to `a80401fb`. Dropping `ALL` and adding back `CHOWN`,
`IPC_LOCK` and `NET_BIND_SERVICE` produced `4401` in all three masks.
The control service kept its container ID and its original masks.

Adding an exact duplicate preserved the worker in both clients. Reversing
the two distinct drops preserved the running worker in DockAir and caused
Docker Compose to replace it. Both workers received identical Linux
capabilities. The checks took 38.336 seconds with DockAir and 51.337
seconds with Docker Compose. [Service configuration](COMPOSE.md#set-linux-capabilities-for-a-service) · [Native verifier](../examples/compose-development/verify-capabilities.mjs)

## Read-only services and host aliases in Compose

DockAir Compose and Docker Compose 5.8.0 both started a read-only Python
service on the stock runtime. Writing to the root filesystem returned
`EROFS` even as root. The non-root process wrote to an 8 MiB `/tmp`, a
16 MiB `/var/tmp` and `/dev/shm`. A 4 MiB read-only tmpfs denied writes.
The guest reported the declared mount flags and modes. Repeating `up` kept
the container and its scratch files. Raising `shm_size` from 12 to 24 MiB
recreated the service, applied the new capacity and cleared its scratch files.
[Filesystem verifier](../examples/compose-development/verify-tmpfs.mjs)

In a separate two-service checkout, both clients applied `extra_hosts` from
map and list syntax. A non-root process looked up IPv4 and IPv6 entries and
made HTTP requests using the configured names. The `host-gateway` entry
matched the guest's default IPv4 route. Equivalent declarations kept the
existing app. Moving an alias from the peer to loopback replaced only the
app, and the next HTTP request returned the app's own response. Both checkouts
restored the initial runtime inventory. [Host alias verifier](../examples/compose-dns/verify-extra-hosts.mjs)

The subsequent stock-runtime acceptance run passed eleven individual native
checks covering Compose capability controls in both clients, attested rebuilds,
two-platform builds and SBOMs, build secrets, Watch, DNS and published ports,
host aliases, tmpfs and one-off jobs. Watch kept both HTTP replicas available
after a failed build, then served the corrected image on both replicas while
their dependency kept its boot ID. Each named check ran once in its own
process. The final inventory matched the initial stopped builder, one network,
zero volumes and all 40 image references and digests. The Apple service
returned to its initial stopped state. The accompanying `make check` passed
784 Swift, 179 Node and 15 Bun tests, with 152 opt-in Swift tests skipped in
that command. [Watch verifier](../examples/compose-watch/verify-dockair.mjs) · [Inventory check](../Tests/DockAirCoreTests/NativePhase2ProfileTests.swift)

## VS Code rebuild of a Compose workspace

The installed VS Code Dev Containers extension rebuilt the Python app in the
Python/PostgreSQL checkout on stock Apple Container 1.7.1. The editor saved
a document and the app committed a row through its database connection.
After a Dockerfile change, VS Code dispatched `remote-containers.rebuildContainer`.
The new app had a different container ID, image digest and Linux boot ID.
The editor read the original text and completed a second clean save 13.361
seconds after the command. Both lifecycle hooks ran once in each app guest.

The database kept its container, boot ID, cluster ID, ext4 volume and committed
row. The check read the row through the replacement app and independently from
PostgreSQL. The full native case took 53.873 seconds with a 2 GiB editor guest.
Closing the isolated profile restored both the gateway and Apple inventories.
[Run the editor check](DEVCONTAINERS.md#compose-workspace-in-vs-code)

## One-off Compose jobs on stock Apple Container

The signed CLI and Docker Compose 5.8.0 both ran a maintenance job with a
quoted `--entrypoint`, including an empty argument. Clearing the entrypoint
with `--entrypoint=` ran the supplied command directly. On a separate Node
service whose image declares both process defaults, both clients applied
`entrypoint: []` and `command: []` across two service generations. The tests
checked the running process's argument vector in `/proc/1/cmdline`.

The same project set `deploy.resources.limits` for that Node service. The
first container's `cpu.max` was `100000 100000` and `memory.max` was
268435456 bytes (256 MiB). After increasing both limits, the replacement
had `200000 100000` and 402653184 bytes (384 MiB). An unchanged `up` kept
the replacement ID and the database-serving primary kept its original ID.
The expanded case took 75.560 seconds with DockAir and 76.328 seconds with
Docker Compose. [Native verifier](../examples/compose-run/verify.mjs)

The signed `dockair compose run` CLI and Docker Compose 5.8.0 both passed
the same migration on Apple Container 1.7.1. A detached `--no-deps`
maintenance job started before either the primary service or its dependency.
It took its own name and had no service aliases or published ports. A second
job waited for a healthy HTTP seed service, read a pipeline through EOF,
combined the input with service and command-line environment values, and
committed the result to SQLite. A newly started primary service read the
same database from its named volume and served it over loopback.

A preview job inherited the primary's command, opted into the service aliases
and published ports, and served the database on a second loopback port. A
failing job preserved empty and option-like arguments, returned exit code
37, and delivered its diagnostic to stderr. Both foreground jobs used
`--rm`. The primary kept its original ID, guest boot and port, and the
detached maintenance job stayed running. Final cleanup restored all 40
native image references and the starting container, network and volume
inventory for each client. DockAir took 41.454 seconds and Docker Compose
took 45.263 seconds. A separate run of the documented migration example
returned `migration-ready` from a second job after the first had exited.
[Run the migration example](COMPOSE.md#run-a-one-off-migration-or-test) · [Native verifier](../examples/compose-run/verify.mjs)

## Private GHCR and ECR with macOS Keychain

On November 22, 2026, DockAir pushed the same Linux ARM64 fixture to private
repositories on GitHub Container Registry and Amazon ECR in Thailand. The
GitHub Packages API reported private visibility. Both providers reported the
same OCI index digest and both returned HTTP 401 for an anonymous read.

For each provider, `docker login` reached DockAir's `/v1.45/auth` and
received HTTP 200. A scoped helper stored the credential under a temporary
loopback authority using Docker's upstream `osxkeychain` v0.9.3. After the
local fixture was removed, `docker pull` retrieved the credential from
Keychain and pulled the private index by digest. The imported root and
Linux ARM64 platform matched on both runs. `docker logout` erased each
temporary item, and the local image inventory returned to its starting state.
[Repeat the private pull](INSTALLATION.md#verify-a-pull-from-a-private-registry)

## Private Amazon ECR in Asia Pacific (Thailand)

On November 22, 2026, DockAir pushed a scratch Linux ARM64 image to a new
private ECR repository in `ap-southeast-7` with immutable tags. AWS
`DescribeImages` and `BatchGetImage` reported the same OCI index digest.
Hashing the returned manifest bytes independently reproduced that digest.
The sole child matched the ARM64 manifest from the local fixture.

The registry's HTTPS responses for both the tag and digest omitted the
`Docker-Content-Digest` header. Both response bodies were 654 bytes and
hashed to the index digest reported by AWS. After removing the local
fixture, the Docker CLI retrieved a short-lived ECR password from an
isolated helper, pulled the exact index through DockAir, and inspected it as
`linux/arm64`. The anonymous manifest read returned HTTP 401.
[Repeat the private pull](INSTALLATION.md#verify-a-pull-from-a-private-registry)

## Live private Docker Hub push and pulls

On November 22, 2026, the Docker CLI logged in through the signed DockAir
gateway on stock Apple Container 1.7.1. DockAir inspected an existing
private Linux AMD64 image. The repository digest matched Docker Hub's
authenticated manifest response. Docker then used a temporary macOS
Keychain entry to pull the same image by digest and verified its platform.

The CLI also pushed a scratch Linux ARM64 image containing one synthetic text
file to a new private tag. Docker Hub returned an index whose sole manifest
matched the locally constructed ARM64 manifest by digest. After removing the
local fixture references, DockAir pulled the published index by digest with
the helper and inspected it as Linux ARM64. Docker Hub returned HTTP 401
for each pinned image after an anonymous token exchange. The original AMD64
tag kept its digest.

Docker logout removed the temporary Keychain entry after each run. The
final Apple Container inventory matched the starting container, network,
volume and image lists, including all 40 image references.
[Repeat the digest-pinned pull](INSTALLATION.md#verify-a-pull-from-a-private-registry)

## Compose network priority on stock Apple Container

The signed DockAir CLI and Docker Compose 5.8.0 each ran two rounds with an
Alpine client attached to two bridges. In both rounds `front` had the higher
attachment `priority` (10 versus 5), and Docker inspect reported it as the
primary network for both clients.

| Gateway setting | Default IPv4 route inside the guest | Guest interfaces observed |
|---|---|---|
| Both `gw_priority` values defaulted to zero | `192.168.66.1` on `front` | `front` on `eth0`, `back` on `eth1` |
| `back` had `gw_priority: 20` | `192.168.65.1` on `back` | `back` on `eth0`, `front` on `eth1` |

Docker inspect and the guest interfaces agreed in all four observations. The
service-level MAC stayed on `front`, and the endpoint-specific MAC stayed on
`back` when the interface names changed. From inside the guest, HTTP requests
to `frontend.internal` and `backend.internal` returned the expected contents
over their respective bridges in every round. DockAir passed in 94.359 seconds
and Docker Compose in 87.579 seconds. Both restored the original native
inventory, including all 40 image references.
[Native priority verifier](../examples/compose-multinet/verify-priority.mjs) · [Compose configuration](COMPOSE.md#network-priorities-and-fixed-mac-addresses)

## Dependency restarts on stock Apple Container

The reference client was Docker Compose 5.8.0. Three networkless Alpine
guests ran on the stock Apple runtime. Each case compared container IDs
and `/proc/sys/kernel/random/boot_id` from inside the running guests.

| Reference operation | Replaced containers | Guests that rebooted |
|---|---|---|
| `up -d --wait provider` after a provider edit | Provider | Provider |
| Project-wide `up -d --wait` after a second provider edit | Provider | Provider and opted-in consumer |
| Repeat unchanged project-wide `up` | None | None |
| `restart provider` | None | Provider and opted-in consumer |
| `restart --no-deps provider` | None | Provider |
| Edit the provider's watched file under `watch --no-up provider` | None | Provider |
| Edit the same file under project-wide `watch --no-up` | None | Provider and opted-in consumer |

The consumer with an ordinary dependency edge kept its original ID and
boot in all seven cases. Teardown restored the gateway inventory.
[Restart usage](COMPOSE.md#restart-a-dependency-and-its-consumers)

The signed DockAir CLI passed its stock-runtime test in 214.864 seconds.
The final build repeated it in 214.423 seconds after the Watch retry path
was updated to wait for a partially copied configuration to finish.
A five-service checkout recorded each guest boot in its writable filesystem.
The opted-in consumer rebooted exactly once on provider recreation, explicit
restart, project-wide Watch restart, sync-and-restart, and a BuildKit rebuild.
It retained its original container ID in every case. A Docker exec read the
new baked marker from the rebuilt provider's new image. An unchanged `up`,
`restart --no-deps provider` and a named provider Watch added no consumer
boot. The ordinary consumer and the provider's prerequisite kept their
original boots, and the separately stopped service stayed stopped through
the restart and Watch checks. Teardown restored the stopped builder and
all 40 native image references. To reproduce the full test, run
`DOCKAIR_TEST_COMPOSE_RESTART=1 DOCKAIR_TEST_BUILD=1 make test-native FILTER=nativeDockAirComposeRestartPropagation`.
[Native restart verifier](../examples/compose-restart/verify.mjs)

### Startup order and replicated migrations

A signed build before the readiness fix refused to start the app because a
`service_started` prerequisite had exited with code 23. The control fixture
used a separate health gate so that both one-shot jobs had already exited
before the app could start. Docker Compose 5.8.0 and the corrected DockAir
CLI both let the app start after exits 0 and 23. A separate project-wide
`--wait` reported the failed readiness check while the app kept running.

With two migration replicas, the fixture held replica 1 running and
released only replica 2. Exit 0 allowed the consumer to run and
`up --wait` to return. A subsequent `start --wait` reused the container
IDs and replica 1's Linux boot. In a fresh project, exit 19 prevented the
consumer from executing. Docker Compose left its container in the
`created` state. DockAir had yet to create it. All five checks
passed for Docker Compose in 80.734 seconds and for DockAir in 79.517
seconds. Both restored the original native inventory.
[Compare the two clients](../examples/compose-optional/verify-order.mjs) · [Dependency conditions](COMPOSE.md#run-a-migration-before-the-app)

The full offline check passed 175 Node tests, 15 Bun tests and 763 enabled
Swift tests. It skipped 138 gated Swift cases. After the native runs, the
Apple SDK matched the original stopped builder, default network, zero
volumes and all 40 image references and digests. Apple Container was
returned to its initial stopped state.

Run the native cases separately with the stock Alpine 3.22 image cached.

```sh
DOCKAIR_TEST_COMPOSE_ORDER_REFERENCE=1 make test-native FILTER=nativeDockerComposeDependencyOrderReference
DOCKAIR_TEST_COMPOSE_ORDER=1 make test-native FILTER=nativeDockAirComposeDependencyOrder
```

## VS Code Rebuild Container on stock Apple Container

The installed Dev Containers extension 0.469.0 in VS Code 1.147.0 ran
`remote-containers.rebuildContainer` after a Dockerfile edit. A remote
editor save before the rebuild reached the Mac checkout. A fresh extension
host then opened the replacement guest, read its new baked marker and
appended a second line to the original file. The second clean save
completed 11.642 seconds after the command. Independent Docker exec and
Mac reads matched both lines. The container, image digest and Linux boot
ID all changed, and Docker reported the old workspace container removed.

The first trial exposed a path comparison in the verifier. Foundation
reported the checkout under `/tmp` while the fixture had opened it through
`/private/tmp`. The verifier checks the writable guest destination, resolved
host path, device and inode. In the second trial the old extension host
deactivated during the command and canceled its outstanding promise.
The successful run recorded one dispatch and required the new host to
complete its own checks. Closing the private editor restored the baseline
of zero containers and volumes, one network and 38 Docker-visible image
references. The successful session is `/private/tmp/dockair-ide-QVvNVd/session.json`.
[Reproduce the editor rebuild](DEVCONTAINERS.md#rebuild-a-dockerfile-workspace-from-vs-code)

## Compose resource labels in the Python, PostgreSQL and Redis checkout

The previous signed CLI rejected the `labels` field on the checked-in
project's default network. On stock Apple Container 1.7.1, the updated
CLI built its Python image and started all three services healthy from
the same file. The Docker CLI found all three containers, the project
bridge and both ext4 volumes by the user-supplied owner label. The same
label was present on the built image. The Python service answered over
its published port. A repeated `up` preserved all three container IDs.

Changing the existing database volume's labels caused a conflict. All
containers kept their IDs. Changing only the app service's labels replaced
that container and updated its labels. PostgreSQL and Redis retained both
their IDs and their stored values. The native case passed in 49.322 seconds
and restored the initial SDK inventory. To reproduce with a running builder,
use `DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_COMPOSE_LABELS=1 make test-native FILTER=nativeDockAirComposeResourceLabels`.
[Label usage](COMPOSE.md#find-resources-by-label) · [Example Compose file](../examples/compose-rebuild/compose.yaml)

### Docker Compose 5.8 event subscription

The standard Compose client failed on this same project before starting
the containers. Its event monitor read `GET /info` and reported that the
daemon had supplied no system time. Direct requests to both `/info` and
`/v1.45/info` confirmed the missing field. DockAir now includes the current
UTC time with fractional seconds in `SystemTime`. The gateway regression
reads both routes and checks that their timestamps advance.

With the fix, standard `docker compose up --no-build --pull never --wait`
brought up the project. Compose Watch rebuilt the app, the replacement
served its edited file on a published port, and the unchanged database and
cache retained their seeded values. The native run passed in 48.624 seconds.
[Compose 5.8 event monitor](https://github.com/docker/compose/blob/v5.8.0/internal/logstream/monitor.go#L237-L259) · [Moby info response](https://github.com/moby/moby/blob/v28.5.2/daemon/info.go#L58)

## Optional Compose dependencies on stock Apple Container

Twelve reference cases ran through Docker Compose 5.8.0 against DockAir. A
dependency missing from the file failed validation in both modes. A declared
dependency in an inactive profile allowed the optional consumer to run and
prevented the required consumer from starting. For both a job that exited
with code 23 and a service with a failing health check, `up -d app` warned
and started the optional consumer. `up -d --wait app` returned failure while
the consumer was already running. Making the edge required blocked the
consumer with either command. Each successful startup was checked inside
the guest, and the run restored the initial inventory.

The signed DockAir CLI passed the native comparison in 66.657 seconds using
stock Alpine guests with a 256 MiB limit and the project's `x-stock` YAML
anchor. The journal recorded three failed migrations and two successful
retries in the same migration container. The required app first started
after a successful retry. The optional health-check consumer answered three
distinct TCP requests before the project readiness check, after that check
failed and after the backend recovered. Its Linux boot ID stayed the same.
The inactive profile created no guest. The test restored the original 40
image references and the container, volume and network inventories. Run
`DOCKAIR_TEST_COMPOSE_OPTIONAL=1 make test-native FILTER=nativeDockAirComposeOptionalDependencies`.
[Dependency conditions](COMPOSE.md#run-a-migration-before-the-app) · [Native verifier](../examples/compose-optional/verify.mjs)

The separate required-migration checkout passed in 19.206 seconds with the
same signed release. Invalid SQL blocked the app. Two successful retries
ran in the original migration container, and the app served the committed row
over its original published port. [SQLite checkout](../examples/compose-migration/compose.yaml)

## Compose replicas on stock Apple Container

The previous signed DockAir CLI rejected `up --scale`. It started the
initial web container in the upgrade test. The new release added a second
replica while preserving the first container's ID, Linux boot ID and
published port. Indexed exec reached each guest, and the client resolved
both guest addresses by service name. A named directory carried writes
between guests while their anonymous cache volumes remained independent.

Watch delivered a host edit to both guests. Scaling up while the host tree
was idle initialized the third guest, and a subsequent edit reached all three.
An overlay with `deploy.replicas: 2` and a new environment value replaced
the first two guests with their original caches and removed the third.
After a gateway restart, stop and start resumed both replicas with their
original container IDs. Scaling to zero removed all service DNS answers,
kept the dependent client and detached the anonymous disks. Bringing one
replica back gave it a fresh cache and preserved the shared data.
The native upgrade test passed in 133.479 seconds with an unchanged SDK inventory.

An independent run with Docker Compose 5.8 on the same Mac also kept its
healthy client and both detached anonymous volumes after scaling its
dependency from two to zero. To repeat the DockAir case, use
`DOCKAIR_TEST_COMPOSE_REPLICAS=1 make test-native FILTER=nativeDockAirComposeReplicas`.
Set `DOCKAIR_TEST_PREVIOUS_BINARY` to the signed pre-replica CLI to exercise
the upgrade path. [Replica example and CLI usage](COMPOSE.md#scale-a-service)

The native Watch rebuild case deliberately broke a Dockerfile `COPY` while
two replicas served HTTP. Both original guests kept serving their original
image. Restoring the edited file triggered one successful build. Both
replacement guests served the corrected image, with a distinct loopback
port for each. The dependency kept its ID, start time and Linux boot ID.
The case passed in 74.078 seconds. Reproduce with
`DOCKAIR_TEST_COMPOSE_ENGINE_WATCH=1 DOCKAIR_TEST_BUILD=1 make test-native FILTER=nativeDockAirWatchRebuild`.

The single-replica Watch regression also passed in 41.463 seconds. It exercised
atomic saves, rename and delete, an unprivileged hook, retry after a failed
hook, restart and reattachment. All three native cases ran once with zero
skips. The final Apple SDK inventory matched the stopped builder, default
network, zero volumes and 40 image references and digests recorded at startup.
Apple Container returned to its initial stopped state. The full local
`make check` passed 175 Node tests, 15 Bun tests and 743 enabled Swift
tests, with 133 gated Swift cases skipped. Native reports are under
`.build/temp/compose-replicas-S7XRBVbm/`.

## Shared Compose volumes, service startup, routing and Dev Container groups

The previous release started Redis on an automatically chosen ext4 disk,
then returned HTTP 409 when its read-only backup service started. The
updated release received the Compose file on stdin and started only Redis
first. It chose a shared directory when creating the named volume. After
Redis saved a key, the second service validated the Redis dump and read
the same SHA-256 checksum. The backup's write attempt failed on its read-only
mount. Redis kept its original container ID. An unchanged `up` preserved both
containers. The native case passed in 17.351 seconds. The SQLite migration also
passed across a failed first run and two successful runs. A single PostgreSQL
container retained an ext4 data directory with owner `postgres` and mode 0700.
[Share a Compose volume](COMPOSE.md#share-a-named-volume-between-running-services)

The previous release refused a Compose network attachment with `gw_priority`.
The updated CLI selected the frontend network as the default gateway for a
client attached to both frontend and backend networks. The test compared the
guest's actual IPv4 default route with the two inspected gateway addresses.
The client also fetched the expected HTTP response by DNS on each network.
The release test passed in 51.270 seconds.
[Compose networking](COMPOSE.md#select-project-files-and-services)

On stock Apple Container 1.7.1, `dockair compose start --wait reader` resumed
the existing container after its Compose image and command changed. Its files
and volume contents survived. A running dependency kept its Linux boot ID.
After a full stop, the same command started the dependency and reader in order
with their original container IDs. The release test passed in 58.975 seconds.
[Stop and resume services](COMPOSE.md#stop-and-resume-services)

The previous release rejected the Dev Containers CLI's `--group-add` request.
With the release fix, PID 1 and a non-root `devcontainer exec` process received
the requested groups. UID 1000 could read a group-owned file with mode 0440.
A control file with the same mode and a different GID denied access. The
Dev Containers CLI repeated both checks after a gateway restart in the same
guest. The native test passed in 7.205 seconds.
[Dev Container configuration](DEVCONTAINERS.md#read-group-owned-files-as-the-remote-user)

`make check` passed with 175 Node tests, 15 Bun tests and 729 enabled Swift
tests. The default Swift run skipped 132 gated cases. The six native workflow
cases above ran individually with zero skips. The Apple SDK postflight matched
all 40 image references and digests, the stopped builder, the default network
and zero volumes. Apple Container returned to its original stopped state.
The native xUnit reports are under `.build/temp/developer-workflows-sYHhBfvO/`.

## Opossum host DNS and Testcontainers system socket on November 22

On stock Apple Container 1.7.1, upstream Opossum 1.1.0 started Nginx,
Python, PostgreSQL and Redis with DockAir's default network anchor running.
The Mac resolved the gateway's project-qualified name to its guest address
through a temporary `dockair.test` resolver. An ordinary-user `curl` got
the PostgreSQL and Redis health results over both that name and the published
loopback port. A GET, POST and second GET returned visit counts of 0, 1 and 1.
The native test passed in 13.378 seconds and removed its project. The signed
CLI removed the temporary DNS registration. [Run the Opossum check](../examples/compose-opossum/README.md#verify-upstream-ingress-on-a-configured-mac)

Java, Go, Python and Node each discovered `/var/run/docker.sock` in a fresh
profile with no Docker host override or saved context. Each client reported
its selected socket, executed its own Alpine workload and matched its
running Ryuk container to the same session. After client exit, the gateway's
container, network and volume inventory returned to baseline in 12.2 s for
Java, 11.2 s for Go, on the first poll for Python and in 12.2 s for Node.
The signed CLI removed the temporary system alias and its ownership receipt.
[Repeat the four-client check](TESTCONTAINERS.md#verify-how-the-four-clients-find-dockair)

The original verifier compared resolved path strings. macOS allowed an
ordinary user to connect through a restricted root-owned symlink while
denying access to its target text. The verifier now compares the underlying
socket's device and inode and queries DockAir through both endpoints. All
three local regression tests passed. [Socket discovery regression](../examples/testcontainers/test_socket_discovery.py)

After DockAir retired the test anchor, an independent Apple SDK check
matched the original stopped builder, default network, zero volumes and all
40 image references and digests. Apple Container returned to its initial
stopped state. The local Opossum report, four-client log and SDK postflight
receipt are under `.build/temp/attended-interop-2DTZLGAS/`.

## Private manifest pins and Testcontainers socket selection

The signed gateway pulled two exact references from a private loopback TLS
registry using the macOS Keychain helper. For the index, Docker's local
image ID matched the registry digest. For the standalone ARM64 manifest,
the local index started with `sha256:9e3ce76f` and contained the requested
manifest `sha256:edb49354`. The previous verifier required the local index
ID to equal the manifest pin. The revised check matched the pinned name,
local index, platform and full child digest. Both references were removed,
logout cleared the test credential, and the registry denied anonymous reads.
The [live Docker Hub run](#live-private-docker-hub-push-and-pulls) subsequently covered both Linux architectures. [Private ECR](#private-amazon-ecr-in-asia-pacific-thailand) passed on ARM64.
[Pull a pinned private image](INSTALLATION.md#verify-a-pull-from-a-private-registry)

All four Testcontainers libraries reported the socket selected by their
client before starting their workload. The same stock gateway passed eight
runs across two modes. Java, Go and Node discovered the per-user socket.
Python used a saved context in that mode and selected the conventional system
socket during its separate clean-profile check. All four also passed with an
explicit private endpoint. Each run matched its guest execution and Ryuk
identities and restored the starting inventory. The subsequent attended run
above covers all four clients through `/var/run/docker.sock`. [Client discovery](TESTCONTAINERS.md#verify-how-the-four-clients-find-dockair)

The upstream Opossum ingress test is now available from the checkout for
a Mac with its project DNS domain configured. It checks ordinary hostname
resolution, HTTP over that hostname and the published port, and the SQL and
Redis responses. The first attempt stopped at the missing resolver before
launching a project. The November 22 attended run above supplied the resolver
and passed. [Run the upstream test](../examples/compose-opossum/README.md#verify-upstream-ingress-on-a-configured-mac)

`make check` passed 175 Node tests, 15 Bun tests and 721 enabled Swift tests
with 131 gated. Native postflight matched all 40 image references and digests,
the stopped builder, one network and zero volumes. Local receipts are in
`.build/temp/developer-acceptance-S1SAuqF7/`.

## Four-service Compose, Testcontainers discovery and VS Code Source Control

The Opossum example's inline Python failed to parse and its old health
response did not query the databases. The repaired example starts Nginx,
Python, PostgreSQL and Redis with the signed DockAir Compose CLI. Nginx
published the only host port. The API reached both backends by service name
and rejected incorrect PostgreSQL credentials with SQLSTATE 28P01. After
all four containers were recreated, PostgreSQL returned the committed row
and Redis returned the original visit count. The native test passed in
51.101 s on stock Apple Container 1.7.1. [Run the example](../examples/compose-opossum/README.md)

Java, Go and Node found the per-user Docker socket automatically in clean
profiles while the system socket was absent. Python selected the system
socket in a clean profile and passed after a Docker context was saved.
Each workload ran with its own Ryuk and cleanup restored the native
inventory. [Client versions, commands and cleanup times](TESTCONTAINERS.md#verify-how-the-four-clients-find-dockair)

In VS Code 1.147.0, a non-root Dev Container user saved and staged an edit
through the built-in Git extension. After the gateway restarted, the same
window unstaged it. A guest Git process independently checked that the
index returned to its baseline commit and that the edit remained on both
Mac and guest. [Source Control verification](DEVCONTAINERS.md#stage-and-unstage-a-saved-file-in-source-control)

Standalone Opossum 1.1.0 timed out reaching both ready databases by IP.
Starting DockAir's normal default bridge anchor first restored authenticated
SQL and Redis traffic in a fresh upstream project. The Mac had no registered
Opossum DNS domain and guest service names still failed to resolve. A separate
attempt to verify the whole upstream stack with a temporary split resolver
and run all four clients through the system socket ended when administrator
authentication timed out. The temporary registrations were absent afterward.
[Bridge comparison](NETWORK_BRIDGE_COLLISION.md#opossum-on-a-fresh-project-network)

`make check` passed 174 Node tests, 15 Bun tests and 720 enabled Swift
tests. Another 130 Swift tests were gated. SDK postflight matched all
40 image references and digests, the stopped builder, the default network
and zero volumes. Apple Container returned to its initial stopped state.
The editor build used the shared BuildKit cache. Local reports are in
`.build/temp/developer-opossum-hQ4ZlW1i/`.

## Compose exec and Testcontainers endpoint discovery

The prior signed release rejected `dockair compose exec` during argument
parsing. The new command resolves a running service owned by the project
and pins its container ID before executing the guest command. The stock
acceptance case pipes JSON into Python's formatter and exercises a real
terminal. It checks separate stdout and stderr, an empty argument, guest
flags, environment, working directory, non-root UID/GID, and exit codes
17 and 37. Requests to a stopped service and a second project that names
the same container are rejected. [Run a service command](COMPOSE.md#run-a-command-in-a-service)

In the checked-in three-service example, `dockair compose exec -T client
wget` returned `frontend-ready` and `backend-ready` from aliases on two
different networks. Repeated startup and teardown passed in the same
48.692 s test. The separate Compose Watch case passed in 40.488 s.
The exec case also started a detached job and released it from a second
command. The final exec test passed in 15.805 s. The secret-backed build
and replacement case passed in 34.966 s after the CLI parser changes.

Java, Go, Python and Node each ran Alpine and checked a unique marker
with the client's normal Testcontainers and Ryuk settings on Apple
Container 1.7.1. The verifier observed each live workload and its
session's Ryuk, matched the ID against the client and checked that the
starting container, network and volume inventory returned. The clients
used clean settings with `DOCKER_HOST` selecting the private gateway.
Mac administrator authentication timed out before the separate default
socket check. Neither the system alias nor its registration was present
afterward. [Run the four-client check](TESTCONTAINERS.md#verify-how-the-four-clients-find-dockair)

Postflight matched all 40 image references and digests, the stopped
builder, the default network and zero volumes. Apple Container returned
to its initial stopped state. The full `make check` passed 173 Node,
15 Bun and 720 enabled Swift tests. Another 129 Swift cases were gated.
An earlier run exceeded the subprocess test's three-second elapsed-time
assertion by 16 ms. The revised regression verifies the timed-out child
PID actually disappears. The local reports are in
`.build/temp/developer-compose-xjHROOj6/`.

## Compose file grants and native two-platform builds

On November 22, PostgreSQL 17.6 initialized through `POSTGRES_PASSWORD_FILE`
on stock Apple Container 1.7.1. With SCRAM enabled for TCP, an incorrect
password was rejected and the mounted value logged in to the `development`
database as `dockair`. The macOS source stayed `0600`. Docker inspect showed
the read-only bind path and contained no password. The project explicitly
granted `mode: 0444` to the database service. Stock VirtioFS can show a
private mode while allowing other processes in that guest to read the bind.
DockAir rejects implicit grants of private files and requests for per-user
read restrictions. [Compose file permissions](COMPOSE.md#mount-a-local-config-or-secret-file)

The service grant and rotation case passed in 49.133 s. It covered a sibling
service without a grant, a config edit, atomic secret replacement and
teardown after source deletion. The build-only case passed in 34.300 s.
A required BuildKit step failed with mismatched inputs, the existing app
continued running, and the corrected build replaced it. The exported OCI
configuration and every filesystem layer were checked for the synthetic
secret. Four focused tests passed, including rotation while a dependency
was starting. [Build-only files](COMPOSE.md#use-a-file-only-during-a-build)

The stock managed Docker driver built, loaded and ran `linux/arm64` and
`linux/amd64` variants of one image in 9.616 s with its existing Rosetta
setting. Both Dockerfile `RUN` steps generated unique UUIDs. Each no-pull
container run returned its corresponding UUID and architecture. Buildx
advertised only `linux/arm64` on that worker. [Reproduce the two-platform build](BUILDKIT.md#build-or-load-a-two-platform-image-through-the-docker-driver)

Four stock networking checks passed again with the updated release. DockAir
Compose service DNS passed in 33.334 s, published HTTP across unrelated
network teardown in 7.912 s, Compose Watch in 44.805 s, and peer DNS plus
published HTTP on the anchored default bridge in 7.466 s.

Dev Containers CLI cloned an offline repository as the non-root `vscode`
user on a named ext4 disk. The first Linux read after rename saw the new
file, and replacement of the workspace container preserved both the commit
and uncommitted edits in 16.782 s. [Use a Linux-volume checkout](DEVCONTAINERS.md#keep-the-git-checkout-on-a-linux-volume)

The native inventory matched its preflight snapshot after cleanup, including
all 40 image references and digests, the stopped builder, the default
network and zero volumes. The Apple service returned to its original stopped
state. Local test reports are in `.build/temp/developer-platforms-yj0rGB5G/`.
The default `make check` passed 173 Node tests, 15 Bun tests and 719 enabled
Swift tests. Swift skipped 128 gated cases in that default run. The eight
named native cases above ran separately and each produced an unskipped
passing report.

## Explicit Compose names, managed build caches and VS Code extensions

On November 22 the pre-change release rejected `container_name` while parsing
the checked-in Opossum Compose file. The updated CLI accepts all four names.
The native test ran a separate two-service project against the signed gateway
on stock Apple Container 1.7.1. Its peer resolved both the service key and
the configured container name to the same IP. Repeated startup kept both
container IDs. After an environment change recreated the backend, both DNS
names returned its new IP and the peer kept its ID. The case passed in
44.516 s. Three focused tests covered configuration parsing, name conflicts
and existing projects. [Compose names and lifecycle](COMPOSE.md#dockair-compose-cli)

The updated Compose CLI also passed its stock Watch test in 39.202 s. The
published HTTP endpoint reflected an edit, an atomic save, a rename and a
deletion. Reattaching Watch observed another edit in the same container.
The dedicated published-port test also passed in 7.653 s while an unrelated
network's containers started and stopped.
[Watch fixture](../examples/compose-watch/verify-dockair.mjs)

Three multi-stage builds through Buildx's default Docker driver verified
cache isolation and reuse on the managed Apple builder in 8.751 s. The
fixture recovered the original guest-generated UUID and restored the
builder to its initial stopped state. [Managed build cache](BUILDKIT.md#docker-driver-build-and-load-through-one-socket)

VS Code 1.147.0 installed Prettier 12.4.0 through the Dev Container's
`customizations.vscode.extensions`. The Linux extension host recorded its
activation. Prettier formatted two JavaScript files on either side of an
8.145 s private gateway reconnect. The Mac and guest independently read the
same formatted bytes. [Editor configuration and results](DEVCONTAINERS.md#format-javascript-with-a-remote-workspace-extension)

After cleanup the SDK matched all 40 image references and digests, the
stopped builder, the default network and zero volumes. Apple Container
returned to its original stopped state. The native results and formatter
receipt are in `.build/temp/developer-workspace-IruXPqQc/`.

The final `make check` passed strict formatting, 173 Node tests, 15 Bun
tests and 715 enabled Swift tests. The default run skipped 124 gated Swift
cases. In the first full run a subprocess timeout assertion took 3.224 s
against a 3 s limit. It passed alone in 0.111 s and in the final full suite
in 2.747 s.

## Shared bridge ownership and private registry inspection

On November 22, two signed release gateway processes shared the built-in
bridge on stock Apple Container 1.7.1. The original release lost the helper
when its owner restarted with the anchor disabled. The updated release
kept it for the second gateway, which successfully resolved a service alias
and served published HTTP. The owner automatically retired the helper after
the borrower released it. The native case passed in 12.757 seconds and
restored its initial inventory. [Two-gateway steps and results](NETWORK_BRIDGE_COLLISION.md#two-dockair-gateways-sharing-the-built-in-bridge)

The signed gateway also served private registry metadata to Docker's Python
SDK over both Basic and Bearer HTTPS authentication. A retag changed the
registry lookup, while an explicit digest still returned the original index.
The registry saw no layer downloads and no image appeared in the native
store. A 4,194,844-byte index previously returned HTTP 502 because Apple's
convenience registry client buffered at most 4 MiB. The final release read
the same index with both authentication modes. The metadata limit is 8 MiB.
[Inspect a registry descriptor](BUILDKIT.md#publish-from-the-docker-driver)

The private provider pull verifier passed six offline checks. The installed
Docker CLI requested the expected helper entry for Docker Hub, GHCR and
private ECR, using synthetic credentials and a local Engine fixture. A
failed pull with a cached digest still failed verification. Each real
provider needs its own authorized image digest and helper before its live
case can be signed off. [Run a private pull](INSTALLATION.md#verify-a-pull-from-a-private-registry)

All 15 stock Phase 2 developer cases passed after the bridge change, along
with the preflight and postflight inventory checks. The profile exercised
Compose service DNS (62.967 s), published HTTP through two unrelated network
lifecycles (8.391 s), Compose Watch across a gateway restart (36.420 s), and
the web, PostgreSQL and Redis stack (48.506 s). [Profile coverage](PHASE2.md#covered-native-cases)

The signed-release logs, passing xUnit results and binary hashes are under
`.build/temp/developer-shared-bridge-Q2EcImAB/`. The first failing control
retained its replacement helper because the fixture compared the literal
paths `/tmp` and `/private/tmp`. Its original gateway retired it. With the
cleanup paths resolved, the pre-change release repeated the bridge failure
and restored the complete initial inventory.

During default verification one oversized image-pull request missed the
expected HTTP 413. Its original curl exit status was unavailable. A wire
check reproduced a related problem: the gateway sent `100 Continue` for a
declared 2 MiB body even though the route accepts 1 MiB. Curl uploaded
1,062,912 bytes before rejection. The updated handler rejects the declared
length before sending Continue. In 35 focused repetitions, curl received
413 with zero bytes uploaded in that handshake. Ordinary curl and chunked
requests also received 413, and a valid 2 MiB image import succeeded.
The wire results are in `.build/temp/http-413-continue-wire-before.log`
and `.build/temp/http-413-after.log`.

The final `make check` passed 173 Node tests, 15 Bun tests and 712 enabled
Swift tests. Swift skipped 122 gated cases in the default run. During a
diagnostic run two additional checks failed, one on reacquiring a temporary
TCP port and one on a subprocess timing bound. Both passed in the final
suite. The full outputs are `check-diagnostic.log` and `release-check.log`
under the run directory above.

The final signed executable repeated the two-process bridge check in 12.737 s
and passed both Docker SDK registry scenarios with the 4,194,844-byte index.
The SDK inventory matched the original one stopped builder, one network,
zero volumes and 40 image references and digests. The stock Apple API service
then returned to its original unregistered state. The executable hash is in
`binaries.json` and the final receipts are in `release-smoke/`.

## Ordinary macOS DNS for a Compose service

With administrator approval, the signed release temporarily registered `dockair.test` with macOS on loopback port 10553. Ordinary `getaddrinfo` returned the running guest's IPv4 address. A Mac `curl` request to the project-qualified name on unpublished port 8080 fetched `dockair-fresh`. After teardown and recreation with Docker Compose, the same URL returned `docker-recreated` from the new container. A final `down` made the system lookup return `ENOTFOUND`. The fixture also checked direct UDP and TCP lookups. The native case passed in 20.845 s on stock Apple Container 1.7.1.

The signed uninstaller removed the resolver file. The verifier removed the empty directory it had created and confirmed that the macOS resolver registration was gone, TCP and UDP port 10553 were free, and the Apple SDK inventory matched its starting state. The logs and xUnit result are under `.build/temp/host-dns-developer-elKJTdZJ/`. [Set up and verify host DNS](SERVICE_DNS.md#resolve-a-service-from-the-mac)

## Compose stop and Dev Container Feature order

The signed `dockair compose stop reader` command stopped a profile-only reader twice while its dependency kept the same Linux boot ID. Resuming the reader preserved its original writable file and the shared volume marker. An all-service stop kept both original container IDs and the volume. The native case passed in 36.627 s. An earlier assertion compared Docker's `exited` representation with Apple's `stopped` label. The final test reads the actual Apple SDK status for that assertion. [Stop and resume services](COMPOSE.md#stop-and-resume-services)

Dev Containers CLI built two local Features on the cached Alpine base with build networking disabled. Without an order declaration, the consumer installer failed because its producer had yet to run. Adding `installsAfter` produced the order `producer`, `consumer`. `devcontainer exec` read back the consumer's copy of the producer's fresh token as UID 1000. The native case passed in 20.191 s and restored the original builder and image inventory. [Local Feature example](DEVCONTAINERS.md#order-two-local-features)

## VS Code forwarded HTTP across a gateway restart

VS Code 1.147.0 and Dev Containers 0.469.0 opened a stock Apple Container 1.7.1 Compose checkout. Mac port 62575 refused connections before Code opened. With the window connected, the Mac fetched the first guest challenge on that port. After an eight-second gateway outage, the same port returned a new challenge. The listener identity, guest boot, app and database container identities and VS Code process stayed the same. Both remote editor saves reached the Mac checkout. Docker inspection showed zero published port bindings before and after. The private client's inspection recovered in 8.315 seconds. [Reproduce the editor check](DEVCONTAINERS.md#compose-service-across-a-gateway-restart)

The first attempt started its HTTP listener with detached Docker exec. DockAir cancels detached exec sessions during graceful gateway shutdown. The subsequent connection was refused inside the guest. The passing fixture starts the listener inside the app process. The transcripts and `editor-forward-receipt.json` are in `.build/temp/host-dns-developer-elKJTdZJ/`. [Exec lifetime](COMPATIBILITY.md)

The final stock-runtime regressions verified published HTTP across two unrelated network lifecycles (7.84 s), Compose Watch file delivery and gateway recovery (36.05 s), and DNS plus published HTTP on the anchored bridge (7.30 s). Each ran once with its gate enabled. The SDK inventory matched the initial stopped builder, one network, zero volumes and all 40 image references and digests. The Apple Container API service returned to its original unregistered state. The default `make check` passed 167 Node, 15 Bun and 703 enabled Swift tests. Swift skipped 121 gated cases. [Bridge and Watch coverage](PHASE2.md#covered-native-cases)

## System-wide Docker socket on macOS

With administrator approval, the signed release installed its conventional system socket alias at `/var/run/docker.sock` on this Mac. An ordinary-user `docker --host unix:///var/run/docker.sock version` reached the temporary DockAir gateway and reported `DockAir 26.1.0`. The release removed the alias and its root-owned registration. A separate filesystem check confirmed both entries were gone. The log is `.build/temp/buildx-developer-3BUnKolN/cli/system-alias-verified.log`. [Socket setup and removal](../README.md#quick-start-without-installing)

## Buildx private base images and SSH forwarding

On November 22, stock Apple Container 1.7.1 and Buildx 0.39.1 passed three native cases.

| Developer workflow | What the test observed | Time |
|---|---|---:|
| Managed Docker driver, private `FROM` | An anonymous pull failed. After helper login, the registry recorded an authenticated download of the newly seeded layer. Builds by tag and by manifest digest exported the private file and the separate build-context file. The Mac used HTTPS for login and the worker read the registry over guest-loopback HTTP. | 9.459 s |
| Remote driver, private `FROM` over HTTPS | One worker published a base to a separate registry VM and was deleted. A fresh worker rejected an invalid credential, then downloaded the base layer over verified HTTPS and exported its exact file. The registry cache import and its uncached control also passed. | 9.867 s |
| Managed Docker driver, SSH agent | A network-disabled `RUN` signed a fresh challenge with a disposable Ed25519 agent. The Mac verified the signature. Omitting the agent caused the required mount to fail. The socket was absent in the following `RUN`. | 15.182 s |

Each case ran exactly once with its native gate enabled. The Apple SDK matched the original 40 image references and digests, one stopped builder, one network and zero volumes after the tests. Apple Container returned to its original stopped state. The managed builder retains its normal internal build cache. The local logs and xUnit reports are under `.build/temp/buildx-developer-3BUnKolN/`. [Private base commands](BUILDKIT.md#build-from-a-private-base-image) · [SSH agent command](BUILDKIT.md#forward-an-ssh-agent-into-a-build-step)

## Named Rosetta workers through the release CLI

`dockair buildkit --worker NAME` now exposes a selected running Apple Container worker through a private Buildx remote socket. Previously only the test harness could select that worker. Buildx identified two separately labeled workers through the signed release CLI. An arm64 Dockerfile step populated a cache mount. A later two-platform build ran arm64 and amd64 binaries and recovered the marker in both steps. After deleting the first worker, the second one recovered a cached UUID from a local cache export. Its uncached control produced a different UUID. The native test passed in 7.920 s. An absent worker and a stopped default builder each produced a startup error without opening a socket.

Two earlier attempts exposed a misspelled BuildKit worker-label flag in the test and a wait in the test's child-process cleanup after the builds had completed. The final run uses the pinned daemon's label flag and reaps the test-owned proxy with a bounded wait. The local results are `.build/temp/buildx-developer-3BUnKolN/cli/final.log` and `final-swift-testing.xml` in the same directory. [Rosetta worker setup](BUILDKIT.md#run-an-amd64-dockerfile-step-on-apple-silicon)

After the named-worker and system-socket checks, an independent SDK comparison matched the starting inventory. Apple Container returned to its original stopped state. `make check` passed strict formatting, 167 Node tests, 15 Bun tests and 702 enabled Swift tests. Swift skipped 119 gated cases in this default run. The release binary passed strict signature verification.

## Developer checkout checks on stock Apple Container

The signed CLI attached a Compose consumer to a custom bridge and a local volume created by an
independent owner. The consumer reached the owner's HTTP endpoint by its network alias, read the
owner's file and wrote a reply to the shared volume. Repeated `up` preserved the consumer ID.
Two `down --volumes` calls preserved the provider, its network, its volume metadata and the reply.
The final native case passed in 19.390 s, including cleanup of its own bridge helper. A separate run against a real older gateway verified that the
new CLI refuses teardown before stopping either service when that gateway cannot protect a disk
reclassified as external. Both containers kept their IDs and the data remained readable.
[External resource example](COMPOSE.md#attach-to-an-existing-network-and-volume)

DockAir Compose started a checkout with a bind at `/app` and a target-only anonymous volume
at `/app/node_modules`. The container saw the checkout and wrote to its own dependency volume.
An unchanged `up` kept the same container. Editing the service environment replaced it and
preserved the dependency volume and its contents. Ordinary `down` retained the detached volume,
while the next `up` allocated a fresh one. `down --volumes` removed the fresh volume and left
the original host files intact. The signed native test passed in 37.720 s.
[Compose volume behavior](COMPOSE.md#dockair-compose-cli)

A fresh Node 22 Alpine checkout began without a `node_modules` directory. With networking
disabled, npm installed a local file dependency onto the anonymous volume. Node loaded the
physical package before and after service recreation. The Mac checkout acquired an empty mount
directory and contained neither the installed package nor a generated lockfile. This native
case passed in 43.762 s.

Dev Containers CLI 0.89.0 loaded a non-root user's login profile on the stock guest. The client's
ordinary `exec` found a profile-only tool by name and read a fresh value before and after restarting
the private gateway. Plain Docker exec and the explicit no-probe control lacked both. The test
kept the same container ID, start time and guest boot ID and passed in 6.880 s.
[Dev Containers coverage](DEVCONTAINERS.md)

Three JUnit cases ran against Apple Container 1.7.1 with Testcontainers defaults and Maven
offline. Nginx served the test file, the PostgreSQL JUnit extension returned 42 over JDBC, and
the session's privileged Ryuk removed a running Alpine container and its network after the JVM
exited. The optional reuse case was skipped in this run. The Apple SDK confirmed the original
40 image references and digests, one stopped builder, one network and zero volumes after cleanup.
[Java cases and reproduction](TESTCONTAINERS.md#testcontainers-for-java)

The installer was exercised with the installed Docker CLI and two disposable Docker configurations.
With an empty configuration, Docker could run but could find neither Compose nor Buildx. Registering
Homebrew's plugin directory made both version commands succeed. The installer reported each result
and preserved the contents of both configurations. [Plugin setup](INSTALLATION.md#guided-installation-and-prerequisite-check)

`make check` passed 167 Node tests, 15 Bun tests and 702 enabled Swift tests. Swift skipped
117 gated cases in the default run. The native workflows above ran with their gates enabled.
The final stock Compose Watch run served published HTTP, delivered edits and atomic saves, ran
a hook as UID 1000 and reattached to the original service after Ctrl-C in 40.893 s. The final
Apple SDK check matched the initial 40 image references and digests, one stopped builder, one
network and zero volumes. The API service was restored to its original unregistered state.

## Layered Compose projects and service profiles

The release CLI merged a base file with an override on standard input, used the second of two
`--env-file` inputs and resolved a bind relative to `--project-directory`. Docker exec inside the
app read the expected environment value and the expected file contents. A default start ran
only the app. Starting the inactive `tools` service by name included its app dependency. Enabling
two profiles added the metrics service and preserved both existing container IDs. After teardown,
a cold start by service name again created just the app and tools. The native case finished in
60.273 s and restored its starting inventory. [Project flags and teardown](COMPOSE.md#dockair-compose-cli)

On the same Mac, Compose service DNS passed in 63.822 s. The app's published port survived an
unrelated network teardown in 8.139 s. Compose Watch passed in 36.172 s, including file delivery
through a gateway restart. After these runs, the Apple SDK matched the original 40 image references
and digests, one stopped builder, one network and zero volumes. Apple Container was restored to its
original stopped state and its API service was absent from the user's launchd domain.

The release binary passed signature verification. `make check` passed strict Swift formatting,
167 Node tests, 15 Bun tests and 698 enabled Swift tests. The default Swift run skipped 112
gated cases. The native checks above ran separately with their gates enabled.

## Developer workspace mounts and macOS Keychain

The signed gateway ran a Docker and Dev Containers workspace matrix on Apple Container 1.7.1.
All six combinations of mounting a directory twice, mounting a file twice and mounting sibling files
kept the writable target writable and rejected writes through the read-only target, in both declaration
orders. Before the fix, reversing the order could make the writable target read-only. An in-place
host edit was visible on the first guest read. Atomic replacements and renames took 0.91–1.21 s
to appear. DockAir accepts `cached` and `delegated`, and returns HTTP 501 for explicit strict
consistency and for a directory mounted alongside one of its immediate files. The native case
passed in 35.056 s. [Workspace modes, example and verifier](DEVCONTAINERS.md#workspace-consistency-on-stock-apple-container)

Docker login stored a disposable credential with the upstream macOS Keychain helper. DockAir
pulled an arm64 image from the test HTTPS registry and matched its seeded OCI index digest.
An incorrect login created no item. After logout the helper reported that the credential was
absent and an independent HTTPS manifest request received HTTP 401. This exercised the Mac's
unlocked Keychain with a private client configuration and loopback registry. Later provider
checks covered [Docker Hub](#live-private-docker-hub-push-and-pulls) and [private ECR](#private-amazon-ecr-in-asia-pacific-thailand).
[Keychain setup and reproduction](INSTALLATION.md#use-macos-keychain-for-one-registry)

## Compose configuration changes and PostgreSQL data

The release CLI replaced an image-only app after an environment edit. Before the fix,
a repeated `up` returned HTTP 409 and required the project to be taken down.
The new app answered on the same fixed port, and its sibling kept its container ID
and shared-volume contents. A missing replacement image left the original app healthy.
The fixture's `$$REVISION` shell expression expanded to `first` and `second` inside the
respective containers. This native case passed in 40.981 s.
[Service recreation and reproduction](COMPOSE.md#apply-a-service-configuration-change)

The checked-in Python and PostgreSQL project built and started through DockAir's Compose
engine using its requested 1 GiB ext4 volume. An HTTP POST committed one visit. Changing
the declared size to 2 GiB failed while the original database and app kept serving.
After an ordinary `down` and `up`, a fresh database container returned the same visit
through SQL. Explicit `down --volumes` removed the volume and its disk. This case passed
in 44.041 s. After both runs the Apple SDK found the original 40 image references and
digests, one stopped builder, one network and zero volumes. The same checkout passed the
ordinary Docker Compose regression in 40.380 s, including a host edit, app recreation and
database persistence across `down` and `up`. [Run the PostgreSQL example](../examples/compose-development/README.md)

## Registry build cache on a fresh Apple worker

Two independent stock Apple BuildKit workers used Buildx remote-driver connections to the same
authenticated HTTPS registry. The first worker exported seven cache records and four layers with
`--cache-to type=registry,mode=max`. It was deleted, including its disk. The second worker
imported the cache and returned the exact random UUID generated in the first build. Both an
uncached build and a change to the input produced different UUIDs. Invalid credentials left the
cache tag absent. An independent TLS client verified the manifest and config digests.
The native case passed in 11.355 s and restored the original resources.
[Buildx cache commands and verifier](BUILDKIT.md#share-a-build-cache-through-a-private-registry)

Apple's managed worker also passed both `type=registry` directions through the standard
Docker driver in 12.714 s. It recovered an independent worker's UUID from the registry,
then built a changed input and exported a new seven-record, four-layer cache. The independent
worker recovered the new UUID from those registry bytes, and `--no-cache` produced a third
UUID. This fixture uses authenticated HTTP on the managed worker's own loopback and a
certificate-verified HTTPS connection for host-side registry inspection.

## VS Code debugging and default Node Testcontainers cleanup

VS Code's bundled JavaScript debugger attached to a non-root Node process in the
Python/PostgreSQL Dev Container. Before and after a private gateway restart, the debugger
stopped at the source breakpoint, read the running Linux process's variables and
resumed it. Both computed totals matched the independently read output, and the app and
database kept their container IDs and start times. [Debugger setup and results](DEVCONTAINERS.md#attach-the-nodejs-debugger)

Node Testcontainers 12.1.0 started a working HTTP service using only `DOCKER_HOST` to
select DockAir and a private Docker client configuration. The native test required every
`TESTCONTAINERS_*` and `RYUK_*` setting to be absent. Ryuk reclaimed both workload
containers, their volume and network in 11.428 s after normal exit and 11.419 s after
SIGKILL. Unrelated resources survived and the original SDK inventory matched.
[Testcontainers configuration and results](TESTCONTAINERS.md)

The `make check` run accompanying the debugger and Testcontainers checks passed strict Swift
formatting and the default suites. Node passed 167 tests and Bun passed 15. Swift reported 805 cases, including
110 skipped by its default configuration. The native cases above ran separately with their
gates enabled. The final native inventory matched the original and Apple Container returned
to its stopped, unregistered state. Ordinary build entries remain in the shared BuildKit cache.

## Publish a build and run it from the registry

On stock Apple Container 1.7.1 the original Docker-driver solve failed with
`Unimplemented` for `push=true`. With the updated release binary, the same
unmodified Buildx 0.39.1 client published two tags in one build. Both registry
tags, both locally saved indexes, `--iidfile` and `--metadata-file` matched
`sha256:c625bb89a00278225ea9aa23712b75b29c015d2a4e1fb9e1880f1e85f0a46680`.
The test verified the child manifests, configs and layer bytes, then pulled
previously unseen names and ran both programs. They returned the unique
marker and the expected Linux machine types, `aarch64` and `x86_64`.

The default build published a provenance statement with the correct subject
for each architecture. The single-platform case returned the registry
manifest digest. Explicit `store=false` published the index and created
zero local tags. The anonymous control reached the registry, failed and
left its remote tag absent. Its locally built image was available to retry.

The managed worker published to an authenticated HTTP registry bound to its
own loopback interface. The Mac inspected and pulled from the same registry
through a TLS relay with a fixture-specific CA. The managed-worker test
passed in 26.771 s and restored every original image reference and digest,
one stopped builder, one network and zero volumes. [Buildx commands and reproduction](BUILDKIT.md)

A separate 3.305 s test used Buildx's remote driver and an isolated Apple
builder with a per-registry CA. The wrong CA caused a certificate error,
and the registry returned 404 for that tag. With the correct CA, the worker
published over verified HTTPS. A separate TLS client hashed the returned
manifest and matched the registry header and Buildx metadata at
`sha256:9ee55212a92787feb571286ed49909118daff443bfe0efee564cb7872d154e44`.
The test configured trust only inside its disposable worker.

The release build and `make check` passed. Node passed 166 tests and Bun
passed 15. Swift reported 797 tests, including 106 skipped by the default
environment. The native publishing, TLS and Compose checks ran separately.

## Two architectures in one DockAir Compose project

The release CLI previously rejected the two-platform list during project
validation. The new stock native run built one local image through the
DockAir Compose CLI, removed the Dockerfile, then ran both services with
`up -d --no-build`. Both returned their compiled architecture and exited
zero. They shared index `sha256:48b4f01291331f4aedc6211f233e7eb1e9cfff184c827c3f5dc4a4411c61114a`.
The 10.822 s check restored the starting inventory.
[Compose example and reproduction](COMPOSE.md#build-one-tag-for-arm64-and-amd64)

## Multi-platform builds through the ordinary Docker socket

On stock Apple Container 1.7.1, the original Docker-driver build rejected
both a two-platform OCI file export and an explicit two-platform `--load`.
The same unmodified Buildx 0.39.1 client now writes the OCI archive and loads
a tagged index through the DockAir Docker socket. The test confirmed the
selected driver was `docker` and that a file-only build created no native tag.

The archive verifier matched the descriptors, configurations and both Linux
executables to the source bytes. The default tagged build retained one
in-toto provenance statement per architecture. After both default and explicit
loads, `docker run --pull=never` executed the arm64 and amd64 programs.
Each returned the run's unique marker, the compiled architecture and the
matching guest machine type. The index ID also matched `--iidfile` and
`--metadata-file`. Explicit load with two tags made the same index available
under both names. The final multi-platform check passed in 18.883 s and
restored all 40 original image references, one stopped builder, one network
and zero volumes. The existing single-platform context, secret, derived
local-image and filesystem export suite passed in 25.951 s.
[Build commands and reproduction](BUILDKIT.md)

## Docker credential-helper token transfers

Using the release CLI, stock Apple Container 1.7.1 and ORAS 1.4.0, an
isolated Docker credential helper supplied an OAuth refresh token for a
two-platform image on a local HTTPS registry. An arm64-only pull retained
the source index identity. Pushing that partial image published its arm64
child and exact layer bytes. A pre-issued registry token then retrieved
the amd64 image. Pushing both platforms reproduced the original index
byte for byte at `sha256:f5fe68ffd0150021225236a2851669516dee6d686634ad71213468bff771f771`.

The fixture checked the repository scopes, rejected invalid tokens and
verified that a different token-service origin and a redirect received
zero requests. ORAS read its registry credential from a pipe. The stock
Basic and Bearer cases also passed login, push, pull, Compose startup
and partial-platform push. All credentials in that fixture were disposable.
Subsequent live runs covered [Docker Hub](#live-private-docker-hub-push-and-pulls)
and [Amazon ECR](#private-amazon-ecr-in-asia-pacific-thailand).

With Apple Container running, use these commands in the checkout to repeat
the stock and opt-in checks.

```sh
python3 scripts/verify-registry-credentials.py --dockair ./bin/dockair --challenge both
python3 scripts/verify-registry-credentials.py --dockair ./bin/dockair --challenge tokens --oras "$(command -v oras)"
```

The release build and `make check` passed. Node passed 166 tests and Bun
passed 15. Swift reported 790 tests, including 103 skipped in the default
environment. The native Buildx and registry checks above ran separately.
An independent inventory comparison after both sets of tests matched every
original image reference and digest, container state, network and volume.
Apple Container was stopped and unregistered again, matching the starting
state. The native logs are in `.build/temp/docker-driver-index.MwPO57/`.

## Compose migration dependency

On stock Apple Container 1.7.1, invalid SQL made the migration exit 1.
DockAir Compose reported the exit code and kept the dependent app from
starting. With the SQL corrected, `up -d --wait` started the app and a
host HTTP client read the committed SQLite row. Another `up` produced a
second migration record while the app kept its ID, start time, named
volume and loopback port 34167. The test passed in 19.247 s.
`down --volumes` and an independent SDK postflight restored one stopped
builder, one network, zero volumes and 40 image references. Apple Container
was stopped and unregistered after the run. [Run the migration example](COMPOSE.md#dockair-compose-cli)

## Non-root VS Code edit and execution

On the stock guest, VS Code saved a Python file into the bind-mounted
checkout and executed it through a workspace task. The program reported
Linux, effective UID 503, user `developer`, working directory `/app`,
and the digest of its saved source. A different challenge passed on the
same app and PostgreSQL instances after the private gateway restarted.
The editor reconnected in 8.267 s. [Reproduce the non-root session](DEVCONTAINERS.md#non-root-editor-tasks)

## Pre-start network aliases on stock Apple Container

Before this change, Node Testcontainers 12.1.0 received HTTP 501 from its
`withNetworkAliases` request. On Apple Container 1.7.1, two fresh guests
now retain both their built-in bridge and their private network interfaces.
The client resolved `private-api`, fetched the expected HTTP response over
the private network and resolved the peer alias. The test passed in 12.159 s.

A second test copied 60 binary bytes into a created container and moved its
image tag from Python to Alpine before calling `docker network connect`.
The Docker ID and original image digest survived, and the guest checked its
hostname. It copied the file to its named volume and served the identical
bytes from the assigned loopback port. This test passed in 15.368 s.
Both tests restored the original stopped builder, one network, zero volumes
and 40 image references. [Reproduction and limits](TESTCONTAINERS.md)

The published-port isolation test passed in 7.831 s, the stock Compose Watch
test in 36.176 s, and the two-network DockAir Compose lifecycle in 46.562 s.
The first lifecycle invocation failed while the debug CLI was being relinked.
The rerun passed with the completed binary. An independent SDK inventory
matched the baseline before Apple Container returned to its original stopped
state.

The final release build and `make check` passed with the migration, non-root
editor and network changes together. The default suite passed 166 Node and
15 Bun tests. Swift Testing reported 781 tests with 101 skipped in the
default environment. The native cases above ran separately.

Fixture regressions cover aborted staging, cleanup across gateway replacement,
ownership changes, and removal of an obsolete resolver file after commit or
rollback. Connecting a running or previously started workload still requires
recreating it. Raw before/after logs and native test reports are under
`.build/temp/node-network-aliases.opGX77/`.

## Host DNS on stock Apple Container

The release CLI on macOS resolved a running Compose service and its Docker
container name to `192.168.65.3` over UDP and TCP. A host HTTP client reached
the guest's unpublished port 8080 and read the expected body. The same
listener returned NXDOMAIN after stopping the service, then answered for
a different container created through standard Docker Compose and serving
different content. A private network alias and an unrelated project name
stayed outside the Mac's DNS records.

The 25.49-second native test also started a private background gateway with
the listener enabled on port 55752. An identical `start` reused it. Requesting
a different port reported the conflict. Stopping the gateway removed its
socket. The stock inventory matched its original one stopped builder, one
network, no volumes and 40 image references and digests.
[Setup and reproduction](SERVICE_DNS.md#resolve-a-service-from-the-mac)

The existing two-network guest DNS test passed in 45.52 seconds. Independent
postflight confirmed the full native inventory, then Apple Container returned
to its original stopped state. The Mac had no installed split resolver for the
test zone. The separate native test for system `getaddrinfo` and hostname-based
`curl` still requires an administrator-approved registration. The direct DNS,
HTTP and inventory reports are in `.build/temp/host-dns.ybP7ho/`.

The final `make check` passed strict Swift formatting, 166 Node tests and
15 Bun tests. Swift Testing reported 764 tests with 98 skipped in the default
environment. The release installed under a temporary prefix, handled matching
and conflicting DNS options against a local gateway fixture, and uninstalled
cleanly.

## DockAir Compose Watch on the stock guest

On November 22 the release CLI started a fresh Python service through DockAir's
Compose engine on Apple Container 1.7.1. The app ran as UID 1000. An ordinary save,
an atomic save, a rename and a deletion all changed its inotify-backed HTTP response.
A guest-only file under an ignore rule survived. A `sync+exec` hook saw the new file
contents as UID 1000. Both restart actions changed the application's boot token.
Two clean Ctrl-Cs and a service-scoped `watch --no-up` reattachment preserved the
app container and its published port. The native test passed in 40.81 seconds.
[Run the Watch example](COMPOSE.md#watch-a-local-project)

A separate checkout deleted a file required by Dockerfile `COPY`. The watcher
reported the failed build, and the original app continued serving on loopback port
37573. Restoring the file through the same watcher built a different image and
served the new contents on port 42366. The test passed in 37.71 seconds. Standard
Docker Compose Watch also passed in 38.65 seconds, including a gateway replacement.
The independent postflight matched the original stopped builder, one network, zero
volumes and all 40 image references and digests.

The initial native run caught a macOS path mismatch. The initial copy succeeded,
but the first live edit timed out. FSEvents reported the physical `/private/tmp`
path while the filter used `/tmp`. The watcher now resolves the physical event
root, including the existing parent of a source file that has yet to be created.
Native transcripts and xUnit reports are in `.build/temp/managed-compose-watch.4niVbR/`.

The release binary passed a temporary-prefix install and uninstall. The installed
bytes matched the build, and its Compose help exposed the new command. The full
`make check` passed strict Swift formatting, 166 Node tests and 15 Bun tests.
Swift Testing reported 751 tests with 96 skipped in the default environment. Three filesystem-backed
regressions cover partial transfers, deletion after a failed hook and restart
retry on a replaced container.

The final release repeated the stock-guest sync test with a lint hook that
rejected a new file after it reached the guest. Deleting the host file removed
the guest copy and let the hook succeed on the same running app. The native
case passed in 42.29 seconds. Its final inventory matched the initial
inventory and the Apple service returned to its initial stopped state.

Node Testcontainers 12.1.0 also started two guests on a private network and
reached an unpublished HTTP port by the server's container name. The resolved
IPv4 address matched the inspected endpoint, and the server observed the
peer's private address. The 10.92-second native test removed both containers
and the network. The independent SDK comparison matched its baseline.
[Run the two-container test](TESTCONTAINERS.md#nodejs-service-name-dns-on-a-custom-network)

## Dockerfile checkout on stock Apple Container

The release build and `make check` passed after the Compose image and volume changes. The check
reported 166 Node tests, 15 Bun tests, strict Swift formatting and 735 Swift tests with the native
opt-ins disabled. The native outcomes below were run separately.

On November 22 DockAir built a fresh copy of the Compose HTTP example, served three different versions, and recovered from a missing Dockerfile input without interrupting the original service. The first container kept its ID and loopback port 33194 through cached startup and a failed forced build. The corrected build served its new file on port 38469. A standalone build created zero workloads and later served its baked output on port 47549 with `up --no-build`. The native case passed in 61.54 seconds. Its before/after SDK inventories matched across 40 image references, the stopped builder, one network and zero native volumes. A separate fixture used a cached build-backed image to verify that a recreated service retained all 300,000 bytes in its image-declared ext4 volume. [Reproduction](COMPOSE.md#build-from-a-checkout)

After the final image-tag and volume changes, a fresh native checkout repeated the build, failure, recovery and standalone-build sequence in 59.00 seconds. The inventory matched again. The Dev Containers CLI also opened the checked-in Python/PostgreSQL project using an ordinary macOS temporary directory. Its 22.21-second run verified a published HTTP write against PostgreSQL, file sharing, lifecycle commands, restart and project teardown. Both named xUnit reports recorded one test and zero skips or failures. [Open the project in VS Code](../examples/compose-development/README.md#open-in-vs-code)

## November 22 developer checkout

`make check` passed with 166 Node tests, 15 Bun tests, strict Swift formatting and 728 reported Swift tests. The opt-in native cases have separate results. A client disconnect with a blocked BuildKit reader had previously left the gateway waiting for EOF. The regression reproduced the hang and completed in 9 ms after the bridge began closing stdin on disconnect.

`make build` produced the release binary in `bin/dockair`. The non-interactive installer installed it under a fresh temporary prefix. The installed executable matched the build's SHA-256, reported version 0.21.0 and exposed the Compose, Watch, socket-alias and BuildKit commands. Uninstall removed the link. This smoke test used the development Mac's existing runtime and toolchain.

The stock [15-case developer profile](PHASE2.md#verified-evidence-and-inventory) passed. A subsequent Node Testcontainers run used automatic host selection and verified Ryuk cleanup after normal exit and SIGKILL in 22.09 s. The image-based Dev Containers CLI verified workspace sharing, lifecycle commands, exec and restart in 5.39 s. Both preserved the original native inventory. Apple Container returned to its original stopped state after verification. The Node 22 Alpine base image remains cached for the framework examples.

## Stock runtime log recovery and private registry transfers

On 2026-11-22, `DOCKAIR_TEST_RUNTIME=/usr/local/bin/container make test FILTER=nativeGatewayRestartRecovery` verified independent stdout and stderr from a real non-TTY Docker workload. `docker logs -f` delivered each stream on its matching CLI descriptor. The guest wrote to both descriptors while the gateway was down following SIGKILL. After restart, `docker logs` replayed the complete history, stream-specific HTTP requests returned the correct Docker frame IDs, and `docker start -a` attached to the new run. The same check verified TTY input and resize recovery.

Run `python3 scripts/verify-registry-credentials.py` with a debug build, the stock Apple Container service, Docker CLI, Compose v2 plugin, Go 1.24 or later, and OpenSSL. The fixture starts an in-memory OCI Distribution registry bound to `127.0.0.1`. It gives the gateway a process-local CA and the CLI a new Docker config with a file-backed test credential helper. Each run generates its own workload, credentials and image tags and removes them on exit.

The release verification used `python3 scripts/verify-registry-credentials.py --dockair bin/dockair`. Both HTTPS Basic and scoped Bearer challenges passed. A wrong password produced a rejected login and Docker push/pull error records with HTTP 401. The valid login used the fixture credential helper. The CLI pushed a generated image, pulled a remote-only tag and recovered the original config label and layer digest. With the same credentials, `dockair compose up -d --wait` pulled and ran another remote-only tag with the default policy and with explicit `missing`. For `never`, the registry saw zero requests and the project had zero containers, networks or volumes.

An extension used Docker CLI 29.10.0 and an isolated credential helper to test the username and automatic personal access token format produced after a Docker Hub device login. DockAir accepted the post-login authentication payload against the local registry. The separate legacy helper record with username `<token>` received HTTP 501 before the registry received a request. Interactive device sign-in remains unverified. A later [live Docker Hub run](#live-private-docker-hub-push-and-pulls) verified a personal access token with real transfers. [Credential behavior](COMPATIBILITY.md)

For each challenge the registry also served an ARM64/AMD64 index. After pulling only ARM64, `docker push` published a one-entry index containing the original ARM64 child, config and layer bytes. The registry received one manifest write under the requested target tag on that push. A repeat push preserved the index digest. The Basic run produced `sha256:c82693eaa8431b52f0d5f4f6b1422b7d2355f2c7406a29b4106ffa9f75dd8aae` and the Bearer run produced `sha256:b82cbec1300e7af7d5902a65a2dd2b57a995c0aecc31f1a0d890a48879f1eab3`. Each fixture embeds a fresh random marker in its image config, so digests vary between runs.

## Image tag/push/pull identity, interrupted export, and a live Engine comparison

**Source contract.** In Moby v26.1.0, both the [classic tag path](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/image_tag.go) and the [containerd tag path](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/containerd/image_tag.go) publish the image ID and familiar tagged target. [Pull](https://raw.githubusercontent.com/moby/moby/v26.1.0/distribution/pull.go) and [push](https://raw.githubusercontent.com/moby/moby/v26.1.0/distribution/push.go) publish the familiar reference and repository; [image event logging](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/image_events.go) adds readable config labels before setting `name`. DockAir uses the `ClientImage` returned by the native tag RPC for the ID, not a later alias lookup. A later lookup supplies labels only if its descriptor still matches. Pull reuses the existing post-pull inspection. A failed optional metadata read does not undo a successful operation.

**Private fixture and native checks.** Before the fix the real CLI fixture failed the image event assertions. `engineLifecycleComparison` now checks the actual request/response and replay path: tag/push/pull, filtering by repository and full target, a moving alias selecting both historical IDs, absence of other-image labels across a retag race, and rejected operations producing no success events. Transfer operations in this fixture are mocked, not network I/O. `interruptedContainerExportReleasesWorkspaceWithoutEvent` disconnects a real Unix-socket client after it reads the first payload byte of a 32 MiB chunked fixture export. The private staging directory is released while the gateway is still running, without an export completion event. Running/stopped successful copies are the positive controls. All six focused tests passed unskipped. Separately, `DOCKAIR_TEST_IMAGE_TAG_EVENTS=1` passed `nativeTagEventUsesReturnedDescriptor` unskipped (1.884 s): one unique alias of cached `alpine:3.22`, tagged descriptor matched the event, digest-checked untag without GC, and identical before/after inventories of all 35 reference/digest pairs. No native transfers were run.

**Live comparison.** Two fresh, independently deleted private Colima VMs ran Linux/arm64 Docker Engine **29.5.2**, not a live 26.1.0 daemon. In the first, a real registry on **guest loopback** received the tagged image; removing the guest alias and pulling it again exercised a real transfer. Normalizing generated container and result image IDs, the seven DockAir container rows matched Engine on order, source image (`alpine:3.21`), name/rename, team label, exit code, and commit fields. Both published `create → rename → start → die → export → commit → destroy`. The three explicit image rows matched in order and actor ID/name/label: tag `(digest, repo:tag)`, push/pull `(repo:tag, repo)`. Timestamps were not compared for equality. Engine also emitted network connect/disconnect, image create/tag during commit, and an `execDuration` die attribute not present in the DockAir projection. An additional Engine untag came from the deliberate registry-pull preparation; that deletion was not part of the fixture sequence.

The second VM ran **independent live `docker events --filter …` queries** over the same fixed window. `type=container` + `image=alpine:3.21` returned the seven lifecycle rows, `event=export` one, and `event=tag` + full original target one. `type=image` + registry repository returned six: tag, push, untag, pull and two subsequent reassignments of another alias. Filtering on that moving alias and `event=tag` selected both distinct image IDs. This is a scoped comparison, not an assertion of identical full streams, native registry parity, or parity across Engine versions.

`make check`: **166 Node, 15 Bun, 696 reported Swift tests (83 opt-in skips)**. Fixture, full gate and native evidence: `/tmp/dockair-image-publish.QJIPr6/{before.log,final-swift-testing.xml,dockair-projection.ndjson,check.log,native-swift-testing.xml,inventory-before,inventory-after}`. First live run: `/tmp/dockair-live.vGmrKR/{events.ndjson,versions.txt,commands.log,cleanup.log}`; filtered replay: `/tmp/dockair-filter.e4yBGA/{replay.log,version.txt,cleanup.log}`. Regenerate the DockAir projection with `DOCKAIR_TEST_EVENT_PROJECTION=1 make test FILTER=engineLifecycleComparison`. No public registry push, global prune, or shared daemon reconfiguration was used.

## Source container identity on starts, export and commit

Pinned Moby v26.1.0: [start](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/start.go) uses the [container event publisher](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events.go); [export](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/export.go) logs after a successful copy; [commit](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/commit.go) adds the comment, result ID and familiar tag (empty without a tag). DockAir’s reconciled starts remain observations, not historical native events. Its export attributes describe the source record captured for the request. Commit result fields remain authoritative even when user labels collide, a deliberate difference from Moby’s copy order.

Five regressions failed before the changes. Ten focused fixture tests passed unskipped afterward: explicit and automatic starts (two retries), a newly observed run vs foreign replacement, reconnect and restart failure paths, running/stopped tar staging vs an actual response copy, export retry and rejection, and commit success/failure. Real Docker CLI commits and an explicit export against one private gateway replayed as exactly two commits and one export with `image=alpine`; internal rootfs staging for commit published no extra export. Both commits carried the source `alpine:3.22` and separate result references; the API fixture checked an untagged commit with colliding labels. No native exporter, native image store, or live Docker daemon was used.

`make check`: 166 Node, 15 Bun and 692 reported Swift tests (82 opt-in skips). Evidence: `/tmp/dockair-container-identities.aXSJCW/{before.log,final-swift-testing.xml,check.log}`.

## Image and name on container health transitions

Moby’s [health monitor](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/health.go) publishes only status changes through the [container event publisher](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events.go). DockAir now reads the current stored name and configured image when publishing the transition, rather than using labels and the name captured when the probe loop started. It does not resolve image tags, change probe scheduling, or rewrite history.

Both regressions failed before the fix. In the supervision fixture an `image=alpine` subscriber replayed `unhealthy` under the original name and received `healthy` live under the renamed container; colliding `name` and `image` labels did not override identity, an ordinary label survived, and a stale run result emitted no transition. Against a private socket, real `docker create --pull=never`, `start`, `rename`, and `events --filter image=alpine --filter event=health_status` replayed both transitions of an unlabeled fixture container with `alpine:3.22` and their respective names. Three focused tests passed unskipped. `make check`: 166 Node, 15 Bun, 692 reported Swift tests (82 opt-in skips). No native workloads or live Docker daemon were used. Evidence: `/tmp/dockair-health-identity.czvjrz/{before.log,final-swift-testing.xml,check.log}`.

## Configured image on observed container exits

Moby’s [exit monitor](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/monitor.go) publishes `die` through the [container event publisher](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events.go). DockAir now includes the configured image when its own monitor observes an exit and the container record is available. No additional exit is inferred or published.

Before the fix a recovered-run fixture with conflicting `image` and `exitCode` labels failed its event assertion, and the real CLI’s image-filtered replay returned no `die` row. Afterward the recovered monitor published one `die` with the real image, exit code `23`, name and ordinary label. A replaced-run fixture saw only the current exit (`17`, not the stale `99`). Against a private gateway, real `docker create --pull=never`, `start`, `wait` and `events` verified that an unlabeled fixture container’s `wait` and `die` both reported `0` and that `image=alpine` found the event. Three focused tests passed unskipped. `make check`: 166 Node, 15 Bun and 691 reported Swift tests (82 opt-in skips). No native workload or live Docker daemon was used. Evidence: `/tmp/dockair-die-image.2rDYpG/{before.log,final-swift-testing.xml,check.log}`.

## Configured image on container rename and destroy events

[Moby v26.1.0's container event publisher](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events.go) copies labels, then sets the configured image and current name. Both [rename](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/rename.go) and [destroy](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/delete.go) use that publisher. DockAir now snapshots the configured image for these two actions; neither the removal path nor the saved labels change.

Before the fix, a private CLI replay filtered by image returned neither event; the API fixture also caught a conflicting user label in both payloads. After the fix the real Docker CLI created (`--pull=never`), renamed and removed a fixture container, then replayed precisely `rename` and `destroy` under `image=alpine` with the renamed actor and `alpine:3.22`. The API fixture also checked name reuse, unchanged resource labels, and no rename event for rejected operations. Four focused tests passed unskipped. `make check` passed: 166 Node, 15 Bun and 691 reported Swift tests (82 opt-in skips). No native images or workloads were modified; no live Docker daemon was compared. Evidence: `/tmp/dockair-rename-destroy.Taypwp/{before.log,final-swift-testing.xml,check.log}`.

## Image selectors on `GET /events`

Source contract: [Moby v26.1.0 `matchImage` / `stripTag`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events/filter.go) and its [vendored reference normalizer](https://raw.githubusercontent.com/moby/moby/v26.1.0/vendor/github.com/distribution/reference/normalize.go). Match either published candidate exactly, as recorded or as its familiar repository; never normalize the filter or query current images. An explicit type filter remains independent.

Before implementation both API regressions and the real Docker CLI failed on `unsupported filter image`. Four focused tests then passed unskipped: exact vs prefix, raw vs familiar, malformed and Unicode raw identities, registry ports and Docker Hub aliases, complete digest/length validation, replay after fixture container removal, matching live creates, and two real `docker events --filter image=…` calls. The CLI used a private gateway/socket with seeded history; the lifecycle test used a fixture runtime. No native images or workloads were modified, and this was not a live Docker-daemon comparison.

`make check`: 166 Node, 15 Bun, 691 reported Swift tests (82 opt-in skips). Evidence: `/tmp/dockair-event-image.ky2UcT/{before.log,final-swift-testing.xml,check.log}`.

## Completion events for container, network and image prune

Moby 26.1.0 publishes empty-ID `prune` events for [containers and networks](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go) and [images](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/image_prune.go). DockAir now reports a normal completion once, after all individual `destroy` or `untag`/`delete` events. Container `reclaimed` is `"0"` because DockAir’s response does not measure container savings; network `reclaimed` is `"0"` by contract (no `SpaceReclaimed` response field). Image `reclaimed` comes from the final successful store-wide collection, not from summing image sizes. No removal, accounting, cancellation or failure policies changed.

Four selected regressions failed before implementation. Twelve focused tests then passed unskipped: ordered live events, empty/legacy/versioned calls, save failure and retry, cancellation, partial untag/deletion, failure to collect image garbage, and a collection that freed bytes without deleting any current image. The real Docker CLI issued label-filtered container, network, image and volume prune requests against a private fixture gateway, then replayed `event=prune`. It saw one summary per request with values `0`, `0`, `8192` (fixture collection), and `0`. No shared resources or native store were pruned. No live Docker-daemon comparison or opt-in native matrix was run.

`make check` passed: 166 Node, 15 Bun and 688 reported Swift tests (82 opt-in skips). Evidence: `/tmp/dockair-prune-events.UQNrmr/before.log`, `final-swift-testing.xml`, and `check.log` in the same directory.

## Volume events: stored driver and completed prune totals

Pinned Moby 26.1.0 sources: [`VolumeStore` create/destroy](https://raw.githubusercontent.com/moby/moby/v26.1.0/volume/service/store.go) and [`VolumesService.Prune`](https://raw.githubusercontent.com/moby/moby/v26.1.0/volume/service/service.go). Explicit creates and explicit/prune destroys identify the volume by name and report the stored driver. DockAir retains existing create-event labels, with `driver` reserved. Completed prunes publish an empty-ID `prune` event with the API response’s byte total encoded as a decimal string. A partial failure retains already-emitted destroy events but emits no completion summary. No selection, deletion or accounting rules changed.

Four focused tests first reproduced the missing metadata and summary, then passed unskipped. Fixtures covered a label collision, duplicate create, repeated removal, partial failure, live destroy-before-prune ordering on unversioned/1.42/1.45 routes, nonzero ext4 allocation and zero-result completion. The real Docker CLI replayed the history of a private fixture store after two removing prunes, a no-op, and rejected requests; exactly two destroy and three completion events appeared. No shared volume, VM or native service was touched; no live Docker-daemon comparison was run.

`make check` passed: 166 Node, 15 Bun, and 686 reported Swift tests including 82 opt-in skips. Evidence: `/tmp/dockair-volume-events.VOO77I/before.log`, `final-swift-testing.xml` and `check.log` in the same directory.

## Engine exec events: correlate create, start and exit

Moby 26.1.0 publishes [`execID` at create and start](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/exec.go), [container actor/name/image metadata](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events.go), and [`execID` plus string `exitCode` at exit](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/monitor.go). DockAir publishes bare actions rather than Moby's command-suffixed create/start: exec argv and environment are not copied into the event stream. Start describes an attempt, not confirmed native startup. Removal may discard a running session before its completion can be recorded.

Before the change the four selected tests failed on missing create events, correlation IDs and actor metadata (`/tmp/dockair-exec-events.mFsns6/before.log`). Eight final focused tests passed unskipped (`final-exec-swift-testing.xml` in the same directory). They include rejected create/start, rename during a session, exit status 0/23/137, metadata overriding colliding labels, failed startup with exit 126, duplicate start, ownership/lifecycle revalidation, and deletion/shutdown behavior. The real Docker CLI ran attached and detached `docker exec` against a private fixture gateway, then `docker events --filter container=detached`: each triplet had a distinct inspectable exec ID, the correct container ID and exit status, and no fixture argv/env marker values. No shared resources, native VM, live Docker daemon comparison or full native matrix were used.

Final `make check` passed: 166 Node, 15 Bun and 684 reported Swift tests (82 opt-in skips; `combined-check.log`). Two earlier full attempts had separate timing failures. The archive-pipe fixture's two-second watchdog closed all 32 writers (`check.log`); the unchanged test passed twice alone and in a Swift suite with only the two new exec tests excluded (`archive1.log`, `archive2.log`, `variant.log`). A subsequent run stopped in four Node fake-child startup/timeout tests before Swift ran (`final-check.log`); all four passed in isolation (`node-isolated.log`). Neither failure reproduced in the final full gate; the timing cause was not established. No deadlines or unrelated test assertions were changed.

## Events: unrelated traffic does not exhaust a filtered live subscription

Previously `Gateway.emit` enqueued every event for every subscriber, and `EventFeed.run` filtered only after dequeue. Two paused subscribers with disjoint filters both disconnected during a burst of start events, losing a subsequent health transition. The deterministic before-fix regression failed four assertions (`/tmp/dockair-event-buffer.7bKhrA/before.log`). Filtering now occurs before enqueue, as in Moby 26.1.0’s [event subscription](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events/events.go) and [publisher topic check](https://raw.githubusercontent.com/moby/moby/v26.1.0/vendor/github.com/moby/pubsub/publisher.go). The 64-entry buffer and disconnect-on-overflow policy remain DockAir-specific.

The fixture pauses both readers without sleeps. One subscriber receives a replayed health transition and both matching live transitions across 65 unrelated starts; the other queues 64 starts and disconnects on the 65th. All 68 emitted events enter global history, including the event that overflowed the start listener. Five focused cases passed unskipped, including full-ring replay, replay/live handoff, unfiltered overflow, and the existing real Docker CLI replay/follow check. Buffer pressure was verified in-process, not inferred from socket timing. No native resources were needed or changed.

`make check` passed: 166 Node, 15 Bun and 682 reported Swift tests (82 skipped opt-ins). Evidence: `/tmp/dockair-event-buffer.7bKhrA/final-swift-testing.xml` and `/tmp/dockair-event-buffer.7bKhrA/check.log`. No live Docker-daemon comparison, throughput benchmark or full native matrix was run.

## Events: action filters for health transitions and exec actions

Moby 26.1.0’s [`matchEvent`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events/filter.go) switches from exact matching to `FuzzyMatch` (literal prefix) for the entire `event` value set when it includes bare `health_status`, `exec_create`, or `exec_start`. This change affects selection only: no additional events, command strings, health probes or native operations.

Before the fix all three focused tests failed: a bare health selector lost both transition events, and bare exec selectors failed to select extended actions. Afterward all three passed unskipped. Table cases cover each trigger, exact and partial action strings, case sensitivity, mixed values and inactive set entries. The fixture supervision path replays an actual `unhealthy` transition and follows its live `healthy` recovery; the real Docker CLI distinguishes bare and fully qualified health selectors against a private gateway. The extended exec action strings are test inputs, not evidence that DockAir emits command-suffixed exec actions. No live Docker-daemon comparison or opt-in native matrix was run.

`make check` passed: 166 Node, 15 Bun and 681 reported Swift tests (82 skipped opt-ins). Evidence: `/tmp/dockair-event-action.67HPBV/before.log`, `/tmp/dockair-event-action.67HPBV/final-swift-testing.xml`, `/tmp/dockair-event-action.67HPBV/check.log`.

## Events: network, volume and scope selectors

Pinned contracts: Moby 26.1.0 [`Filter.Include` / `fuzzyMatchName`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events/filter.go), [`FuzzyMatch` / `ExactMatch`](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/filters/parse.go) and [network event attributes](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/events.go). Selection uses the published actor ID or `name`; `type` is an independent filter. No native inventory or resource lookup is needed on replay. Scope selects only among published scopes (currently `local`); this does not implement Swarm events or add a persistent log.

The original code rejected the new selectors, including through the real Docker CLI (`/tmp/dockair-event-select.yQNfU6/before.log`). Two focused Swift tests cover prefix and scope semantics, value alternatives, composition across keys and cross-type collisions. A fixture-backed network create and removal confirm that replay and live destroy carry the real name/driver even when user labels collide, with other labels preserved; filtering those historical attributes still works after removal. The real Docker CLI fixture checks a network-name prefix, the same selector without a type restriction, an unmatched scope, and a volume prefix across history and live delivery. All three focused tests passed unskipped (`/tmp/dockair-event-select.yQNfU6/final-swift-testing.xml`). Only private fixture resources were used; no shared network, volume, or native service was modified. No live Docker daemon comparison or full native matrix was run.

The initial full gate exposed one obsolete prune-event expectation across all three route versions: it expected just `team=blue`; the payload now also has `name=b-unused` and `type=bridge`. The assertion now checks the complete metadata on both removed networks. The selected prune regression and final `make check` passed: 166 Node, 15 Bun, 680 reported Swift tests (82 opt-in skips). Full log: `/tmp/dockair-event-select.yQNfU6/final-check.log`.

## Volume list: dangling boolean and container references

Moby 26.1.0’s [`filtersToBy`](https://raw.githubusercontent.com/moby/moby/v26.1.0/volume/service/convert.go) maps `dangling` to `ByReferenced(!dangling)` using [`GetBoolOrDefault`](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/filters/parse.go), not the network-list single-spelling rule. Before the change invalid values could silently select referenced volumes, and conflicts could select every volume. All three new tests reproduced the gap on the original code (`/tmp/dockair-volume-list.jlz3LZ/before.log`).

`make test FILTER=volumeListDangling` covers validation on an empty catalog, array and boolean-set forms, unknown values alone or mixed with recognized values, aliases, conflicts, composition, named and anonymous volumes, stopped owner records and release only after the last reference. Four real Docker CLI calls against a private fixture gateway checked both successful output and errors. All three focused tests passed unskipped (`/tmp/dockair-volume-list.jlz3LZ/final-swift-testing.xml`). Listing needs no native service: all volumes/container records were in a disposable store, no VM was started, and no shared volume was touched. No live Docker-daemon comparison or opt-in native suite was run.

`make check` passed: 166 Node, 15 Bun and 678 reported Swift tests including 82 skipped opt-ins (`/tmp/dockair-volume-list.jlz3LZ/check.log`). Volume prune/removal behavior is unchanged.

## Network list: dangling filter

Moby 26.1.0’s [`FilterNetworks`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/network/filter.go) accepts one distinct `0`/`false`/`1`/`true` value and never treats a predefined network as dangling. DockAir maps use to local workload memberships, not the list row’s empty `Containers` map. No Swarm service support or live Docker-daemon comparison is implied.

Four focused tests passed unskipped. API fixtures covered idle and used custom networks, a stopped record with primary and secondary memberships, foreign configured/live endpoints, an owned DNS helper versus a name collision, bridge classification, hidden foreign networks, value validation, scope/type/label composition, batched reads, ownership changes, and inventory failures (`503`, no partial rows). The real Docker CLI selected both used and unused custom networks against those fixtures. The native case (`DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_NETWORK_LIST=1 make test FILTER=nativeNetworkListScopeDockerClient`) verified `dangling=false` returns the existing bridge and `dangling=true` excludes it through a private store/socket; native network IDs were unchanged. Custom endpoint classification was fixture-tested, not exercised on a live workload. No native resources were created, pruned or removed.

`make check`: 166 Node, 15 Bun, and 675 reported Swift tests (82 skipped opt-ins). Focused xUnit: `/tmp/dockair-network-dangling.P7ZCVi/final-swift-testing.xml`; full gate: `/tmp/dockair-network-dangling.P7ZCVi/final-check.log`. The full opt-in native matrix was not run.

## Network list: scope filtering

`GET /networks` now applies `scope` to the same `Scope` value it returns, without another native lookup. The contract follows Moby 26.1.0's [`FilterNetworks`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/network/filter.go): scope uses exact matching, not name-pattern matching. The fixture test `networkListScopeFiltersVisibleRowsOnly` covers the default bridge, a managed network and a foreign native network, repeated values, combinations, inactive sets, nonmatches and malformed filter shape.

`DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_NETWORK_LIST=1 make test FILTER=nativeNetworkListScopeDockerClient` runs the real Docker CLI against a private gateway over an already-running native service with the default network. Four CLI calls checked local, swarm, repeated scopes with builtin type, and local with custom type; native network IDs were unchanged. The custom-network positive case was fixture-tested, not created on the host. Both selected tests passed unskipped (`/tmp/dockair-network-scope.ObrX8j/test-swift-testing.xml`). The combined working tree, including the preceding image-list changes, passed `make check`: 166 Node, 15 Bun, 672 reported Swift tests including 82 opt-in skips. No live Docker daemon comparison or full native matrix was run.

## Image-list creation-time filters: Docker CLI and cached native catalog (2026-11-18)

**Scope:** `GET /images/json`, `docker image ls --filter before=…`, `since=…` and `until=…`. This is a read-only compatibility increment over one cached image inventory, not a pull/VM feature or an ancestry implementation. Source contracts: Moby 26.1.0 [image-list filtering](https://github.com/moby/moby/blob/v26.1.0/daemon/images/image_list.go) and [cutoff parsing](https://github.com/moby/moby/blob/v26.1.0/api/types/time/timestamp.go), plus pinned Apple's `ClientImage+ImageResource.swift` earliest-variant index creation convention. The work is based on `ede9555` and remains uncommitted at this verification point.

**Contract:** exclusive oldest-before/newest-since/earliest-until boundaries, ANDed with existing label/reference/dangling filters. Anchors resolve from the unfiltered snapshot by stored reference or existing image-ID prefix convention, with no image lookups or accounting calls. Durations share one clock/timezone; until inputs retain the existing bounded prune-time syntax. Exact raw OCI nanoseconds survive native Date encoding; malformed required metadata and disagreeing aliases fail closed. Unknown dates are not synthesized as observed epoch zero. Known image-summary seconds use floor semantics, including negative epochs. See [compatibility limits](COMPATIBILITY.md#image-creation-time-filters).

**Focused validation:** eleven tests passed in **0.050 s** (`/tmp/dockair-image-time-unit-final.log`). Coverage includes one-nanosecond strict boundaries and ties, repeated/mixed cutoffs, normalized names/stored digests/full and short IDs, anchor selection despite label/reference projection, order-independent aliases, missing/ambiguous anchors, empty/inactive filters, validation before inventory, unknown/epoch/Go-zero dates, malformed/conflicting metadata, earliest variant selection, full Gregorian range and pre-epoch offsets, invalid/leap calendars, trailing data, long fractions and floor-second summaries. Four real Docker CLI fixture cases cover before/since/until and combined boundaries through an isolated socket/configuration.

**Native validation:** `nativeImageListCreationTimeFilters` passed in **3.287 s**, with exactly one successful, unskipped xUnit testcase. Four actual Docker CLI cases ran against **24 cached native image IDs**: full-ID before, short-ID since, nanosecond Unix until and named-reference before. Expected sets were constructed from the original OCI timestamps independently of the production window; image references/IDs and full container inventories were unchanged afterward. No images, tags, containers, networks, volumes or VMs were created, pulled, retagged or removed; no native service was started/stopped. The private gateway/socket/configuration were removed. Evidence: `/tmp/dockair-image-time-native-final.log`, `/tmp/dockair-image-time-native-final-swift-testing.xml`.

**Review findings and fixes:** bounded read-only reviews used **`openai/gpt-6.1-terra`**. The initial implementation reused the user-cutoff parser for OCI metadata: its calendar lower bound rejected valid pre-1970 creation dates, while its intentionally abbreviated date forms admitted invalid OCI strings. Deterministic regressions reproduced both errors before a separate strict metadata decoder fixed them (`/tmp/dockair-image-time-before-parser.log`). Follow-up regressions reproduced a 128-byte timestamp cap rejecting valid long fractions and `unixDate` truncating a negative fractional creation time toward zero (`Created: 0` instead of `-1`), in `/tmp/dockair-image-time-before-summary.log`. The byte parser now validates arbitrary fractional tails with constant working storage and truncates precision to nanoseconds; summaries share its exact floor seconds. `PruneTime.swift` and destructive-operation syntax were not broadened. The gap was that the original fixtures covered ordinary post-epoch timestamps, not the distinction between user cutoff syntax and OCI schema or negative summary semantics. The final read-only review found no remaining correctness blocker in its inspected scope; it did not independently run tests.

**Final gate:** `make check` passed **166 Node**, **15 Bun**, strict Swift formatting and **670 reported Swift tests**, including **81 skipped opt-in cases**, in **7.085 s** for the Swift run. `git diff --check` passed. Full evidence: `/tmp/dockair-image-time-check.log`. This increment did not rerun the Python/.NET Testcontainers workloads or the full native matrix, and does not claim live Docker-daemon parity. Earlier evidence below remains historical rather than a fresh result for this increment.

## Filesystem changes: Docker CLI and docker-py `diff` (2026-11-17)

**Scope:** `GET /containers/{id}/changes`, `docker diff` and Docker SDK for Python `Container.diff()`. Native image/rootfs provenance and Linux metadata traversal replace the earlier unsupported response; tar exports and OCI layer digests are not used as path-change evidence. The metadata contract is modeled on Moby 26.1.0's generic `ChangesDirs`, **not content hashes or a claim of exact overlay-driver parity**. One deliberate special-file delta uses exact POSIX directory types instead of Moby's raw `S_IFDIR` bit test (which also matches block/socket modes); size/mtime and directory-replacement fixtures cover the difference. Source references: [recursive kinds](https://github.com/moby/moby/blob/v26.1.0/pkg/archive/changes.go), [Linux collection/capabilities](https://github.com/moby/moby/blob/v26.1.0/pkg/archive/changes_linux.go), [metadata fields](https://github.com/moby/moby/blob/v26.1.0/pkg/archive/changes_unix.go). No live Docker-daemon parity run was performed.

**Implementation:** `ContainerDiff.swift`, `ContainerDiffCapture.swift`, `ContainerDiffScript.swift`, `ContainerDiffExt4.swift`, `NativeContainerDiff.swift`, a default-unsupported runtime port and descriptor-pinned internal helper creation. The base is the native container configuration's immutable original descriptor/platform, even after retagging. A running snapshot uses Apple's freeze/copy/thaw; created/stopped sources use owned APFS clones. Linux inspects two private read-only block disks in a networkless 512 MiB helper, with no target execution or host extraction. The helper is removed before results are returned. Run/configuration, disk/cache identity and initial bundle are rechecked. Dirty/recovery-required snapshots fail closed without repair.

**Focused gate:** nine tests passed in **0.303 s** (`/tmp/dockair-diff-unit-5.log`), including three route-alias cases. Coverage includes metadata fields/capabilities/device numbers and timestamp precision, recursive parent/add/delete/type-replacement rules, empty results, FIFO/socket/device/symlink representations, real no-follow traversal of owned temporary directories, hardlinks, FIFO creation, Unicode byte identity, malformed paths/kinds/JSON, duplicate rows, mounts and component boundaries, byte/entry/depth bounds, cancelled execution, ownership/run/configuration changes, and mutation serialization for versioned/trailing/repeated-slash routes. Dirty ext4 state/recovery checks are synthetic superblock fixtures; native crash/dirty-journal recovery was **not** exercised. Python algorithm fixtures run through `/usr/bin/python3`; capability reads are mocked only in this Darwin traversal fixture, while the Linux native helper performs real xattr reads.

**Native Docker CLI:** `nativeDockerContainerDiff` passed in **6.001 s**, with exactly one successful unskipped xUnit testcase. One owned 256 MiB/one-vCPU Alpine workload, random image alias and transient 512 MiB inspectors; cached images only. Verified an empty never-started diff; added/nested paths, changed file contents/mode and deleted image file; FIFO, hardlink and symlink metadata without symlink traversal; versioned raw API rows; no inspector mounts in the workload; clean stopped diff; and the original Alpine comparison after **only the test-owned alias** was retagged to Python. Native container inventory returned to its exact baseline, private `diff-*` staging was empty, and the alias was gone. The final native rerun passed in **5.869 s**, again as exactly one successful unskipped testcase, and additionally verified traversal of a mode-`000` directory owned by guest uid/gid `123:456` without adding capabilities. Evidence: `/tmp/dockair-diff-native-1.log`, `/tmp/dockair-diff-native-swift-testing.xml`, `/tmp/dockair-diff-native-final.log`, `/tmp/dockair-diff-native-final-swift-testing.xml`.

**Python integration:** complete `nativeTestcontainersPython` passed in **69.756 s**, with exactly one successful unskipped xUnit testcase and the wrapper asserting **17 passed**, no failures and empty private container/network/volume stores. The added SDK test covers empty never-started, running and clean stopped diffs, added/changed/deleted paths, nested parents, FIFO/hardlink/symlink handling and exclusion of writes to an owned bind mount; the host bind contents remain intact. This reran the existing module, build, Ryuk, lifecycle, top, events and stats coverage rather than testing only the new method. Evidence: `/tmp/dockair-python-diff-native-1.log`, `/tmp/dockair-python-diff-swift-testing.xml`.

**Review findings and limits:** two bounded read-only reviews used **`openai/gpt-6.1-terra`**. The first found missing native stdout/stderr attachment flags (the fixture probe had forwarded streams regardless), `noload` without a journal-state check, incomplete guest-init cache preflight, and lack of hard native RPC deadlines. Attachment assertions plus native execution now cover the first; ext4 state/recovery checks address the second; init/cache/kernel preflight addresses the ordinary missing-cache path. The follow-up established no remaining blocker in its reviewed scope, but did not independently rerun native tests. Two upstream limits remain explicit: another client removing init cache after preflight may cause Apple's server to refetch it; snapshot/create/start RPCs have no response deadline, so the 180-second timeout is **cooperative**, and a stalled call can retain ownership/staging indefinitely. Cancellation drains those calls instead of disconnecting a frozen filesystem. Cleanup failure retains staging and returns an error. Other gateways/native CLI mutations are outside this gateway's gate. See [all bounds and deliberate differences](COMPATIBILITY.md#filesystem-changes).

**Final local gate:** `make check` passed: **166 Node**, **15 Bun**, strict Swift formatting and **658 reported Swift tests**, including **80 skipped opt-in cases**, in **7.197 s** for the Swift test run (`/tmp/dockair-diff-check-final.log`). The earlier complete gate also passed in **6.937 s** (`/tmp/dockair-diff-check-1.log`); the final rerun includes the explicit POSIX special-file-delta assertions. `git diff --check` and Python AST parsing passed. Final native container inventory contained only the pre-existing `buildkit`, running. The full opt-in native matrix and .NET gate were not rerun for this increment.

## Guest process tables: Docker CLI and docker-py `top` (2026-11-17)

**Scope:** `GET /containers/{id}/top`, `docker top` and docker-py's `Container.top()` now expose the owned running workload's guest process table. Default `-ef` and custom `-o pid,ppid,user,args` were verified against cached Alpine 3.22/BusyBox on Apple Container **1.7.1**. PIDs and displayed columns come from the guest, not macOS or Docker's Linux host. The reporting process is excluded. This is a bounded compatibility slice, not certification of every image's `ps` or arbitrary procps options.

**Root cause / implementation:** the route previously returned `501`. Apple has no public host-side workload process-list API, but the native exec probe confirmed that guest `ps` sees the workload's isolated PID namespace. `ContainerTop.swift` uses the existing cancellable `archiveExecute` transport. A fixed shell program prints its PID and `exec`s `ps`; preserving the PID lets the parser remove exactly that inspection process. User `ps_args` is whitespace-separated positional argv, never interpolated into shell text. Root, working directory, PATH and locale are explicit. Parsing follows Moby's ASCII-whitespace/final-column approach and returns `Titles`/`Processes`; it requires one unmodified `PID` header, rejects header remapping/equals-form options, and bounds execution to ten seconds, capture to 1 MiB, output to 64 columns/10,000 rows and arguments to 4096 UTF-8 bytes/64 words. Guest errors and unsupported/malformed output remain errors, never an invented empty process table. The [Moby 26.1.0 source](https://github.com/moby/moby/blob/v26.1.0/daemon/top_unix.go) informed the wire/default/parsing contract; no live Docker-daemon comparison was run.

**Gate correction found during review:** a suffix-only mutation classifier did not match route dispatch's handling of trailing slashes. A controlled fixture suspended guest exec startup and showed a concurrent volume-create mutation running during `/v1.45/containers/id/top/?ps_args=-ef`. The query itself was not the problem (`Request.path` already separates it). Classifying the last nonempty path segment, as dispatch does, fixes the bypass; the same suspended-exec test now proves the mutation stays queued until top finishes. Ownership is checked before exec, but there is no cross-client transaction against concurrent direct native CLI/other-gateway changes.

**Focused evidence:** nine fixture/contract tests cover the original unsupported route, default/custom argument handling, literal shell metacharacters, early rejection, guest-root/PATH/locale settings, PID columns in different positions, final-command/Unicode whitespace, inspection-row exclusion, empty tables, malformed headers/rows, 10,000-row and 1 MiB limits, missing/stopped/replaced resources, guest errors, cooperative cancellation, gate release and the trailing-slash regression. The original route and trailing-slash tests were each observed failing before their respective fixes.

**Native evidence:**
- `nativeDockerContainerTop` passed on the final binary in **0.868 s**. A private socket and Docker config selected a one-vCPU/256 MiB cached Alpine workload with `--network none --pull=never`. The real Docker CLI and raw API returned only `PID=1`, `sleep 300`; custom columns matched. A no-PID format was rejected, an attempted `;touch` argument failed without creating the target guest file, and stopped top returned `409`. Removal emptied the private container store and restored exact native container identities. xUnit verifies one successful, unskipped expected testcase.
- The complete `nativeTestcontainersPython` matrix passed in **296.584 s**, with **16 passed** checked by the Swift harness. The new direct SDK test covers default/custom `top`, absence of the reporting process, guest PID 1 and stopped-container errors. All prior lifecycle, archive, network, build, Ryuk, database and Kafka scenarios also passed. The private store ended with no containers, networks or volumes. xUnit verifies one successful, unskipped native harness testcase. The Dockerfile scenario started the existing shared builder; it was left available, not deleted/stopped as though test-owned.
- Final `make check` passed strict formatting, **166 Node tests**, **15 Bun tests** and **648 reported Swift tests including 79 skipped opt-in cases**, in **7.522 s** excluding compilation/script tests. Python syntax and `git diff --check` passed. The full native matrix and the older 73-call SDK probe were not rerun.

**`diff` feasibility, not implemented:** DeepSeek V4.1 Flash 1017 reconnaissance was checked against the local pinned sources. `ContainerClient.export(id:archive:)` delegates to `ContainersService.exportRootfs`, which snapshots a running ext4 disk and exports it through `EXT4Reader` (or exports a stopped disk directly). Those are whole-filesystem exports, not added/changed/deleted path lists; OCI `diffIDs` are layer digests. A safe `/changes` implementation still needs consistent base-image/current-rootfs materialization, metadata/content comparison, mount exclusions, layer/whiteout semantics, ownership and resource bounds. A guest `find` listing would not establish Docker change kinds, so `diff()` remains `501` rather than reporting fabricated changes.

## Testcontainers for .NET 4.17.0 (2026-11-17)

**Summary/scope:** `examples/testcontainers-dotnet` adds six sequential smoke scenarios with Testcontainers **4.17.0**, Docker.DotNet.Enhanced **4.3.3**, Npgsql **10.0.0** and default privileged Ryuk **0.14.0**. `packages.lock.json` pins dependency hashes and the harness uses locked restore. Verified with .NET SDK **10.0.404** on Apple Container **1.7.1**. The [matrix](TESTCONTAINERS.md#testcontainers-for-net) covers nginx lifecycle, port/HTTP/log waits, pre-start injection, exec streams and exit codes, file copying/mode, restart, network aliases, a one-shot exit, PostgreSQL and Redis host access, and Ryuk cleanup of a deliberately undisposed container, network and mounted volume.

**Symptoms and root causes:**
- Ryuk creation first failed with `501 ... does not support option Name`. Docker.DotNet.Enhanced 4.3.3's create model serializes `Name`/`Platform` into both the query and JSON body. `Gateway.createContainer` accepted only Dockerode's lowercase echoes, so strict configuration validation rejected the PascalCase fields.
- After that fix, Ryuk's log wait failed. `UntilMessageIsLogged` sends `since` equal to the container creation time (floored to Unix seconds) and disables timestamps. DockAir rejected every nonzero `since`; .NET's error-reporting fallback then requested timestamps and masked the initial error with `501 ... log option timestamps`. Apple's log has no per-line times, so implementing arbitrary time filtering would invent information.
- Once Ryuk was ready, nginx's internal-port wait failed decoding `$.ProcessConfig.tty`: the .NET exec request omitted optional fields and `execInspect` copied missing JSON values through as `null`, instead of the boolean defaults its typed decoder requires.

**Fix:** `createContainer` validates and strips both cases of the query echoes, including mixed aliases. `validateLogSince` permits a nonnegative numeric Unix boundary only at or before persisted container creation; such a bound cannot exclude guest output, so it needs no per-line timestamps. Later boundaries, timestamped output and nonzero `until` remain unsupported. Explicit example log reads use `timestampsEnabled: false`. Exec inspection emits boolean defaults for `OpenStdin`/`OpenStdout`/`OpenStderr`/`ProcessConfig.tty` and an empty string for omitted `ProcessConfig.user`, preserving explicit overrides.

**How found / coverage gap:** the pinned real client exposed three protocol shapes not covered by the existing language slices. Fixture tests reproduced the create rejection and null defaults before their respective fixes. The log test checks exact nanosecond boundary comparisons and unchanged framed HTTP bytes, and preserves rejection of later bounds. No timestamped output was fabricated and no unrelated production behavior or timeout was changed.

**Validation:**
- `dotnetCreateQueryEchoesAreValidatedAndRemoved`, `execInspectUsesTypedDefaultsWhenCreateOmitsOptionalFields`, `logSinceOnlyAcceptsBoundsAtOrBeforeCreation` and `preCreationLogSinceReturnsTheUnmodifiedCombinedLog` pass, alongside the existing Dockerode regressions.
- `nativeTestcontainersDotNet` passed first in **85.208 s**, then in **41.220 s** after formatting and fallback-cleanup hardening. The final xUnit artifact contains exactly one successful, unskipped expected testcase. All six scenario markers were checked; the private gateway ended with no containers, networks or volumes, and native container identities exactly matched the baseline (the existing stopped builder was preserved).
- Final `make check` passed: **166 Node tests**, **15 Bun tests**, strict Swift formatting and **638 Swift tests reported, including 78 skipped opt-in tests**, in **6.868 s** excluding compilation/script tests. `git diff --check` passed.
- The first full gate failed an old assertion that `since=123` must be rejected, and the unchanged BuildKit solve-order test's two-second wall-clock check. The former now tests a far-future boundary, preserving rejection coverage for actual filtering. The latter passed in isolation in **0.229 s** and on the complete rerun; its implementation and deadline were not altered. Initial logs remain in `/tmp/dockair-dotnet-check-1.log` for this session.

**Isolation and limits:** the harness strips inherited Docker/Testcontainers settings, uses a private socket, HOME and Docker config, and checks DockAir's `/info` before resource creation. Fallback cleanup uses the private store and checks native container ownership and the pre-existing-name baseline. The service was started with kernel installation disabled; no pre-existing container was started/stopped and no global prune or Docker-context change was used. Downloaded packages/images remain cached. This is not the full native matrix, all-module certification, .NET build/reuse/SIGKILL coverage or arbitrary log filtering. Python `top`/`diff` remain open.

## Testcontainers for Python 4.15.0 (2026-11-17)

**Scope:** `examples/testcontainers-python` has 15 pytest tests, locked by `uv.lock` (Testcontainers 4.15.0, docker-py 7.2.0 and pytest 9.2.0, on CPython 3.14.7 here). Eleven use Testcontainers: a generic nginx flow, exit codes and streams, mounts, network aliases, a Dockerfile build, Ryuk's cleanup after a killed session, and the PostgreSQL, MySQL, MongoDB, Redis and Kafka modules. Four call the Docker SDK directly. Testcontainers runs with its defaults, including the Ryuk 0.8.1 it pins. The table in [TESTCONTAINERS.md](TESTCONTAINERS.md#testcontainers-for-python) lists what each checks.

**Fixes it needed**, each in its own entry below: Moby's name for a missing image, Moby's boolean query values, tar archives as Python's tarfile writes them, stderr-only log requests, docker-py's exec `Container`, followed logs that end with a removed container, and chunked streams.

**SDK probe:** a script of 73 common docker-py calls ran against a scratch gateway. After the fixes, ten still fail, all known limits: log `timestamps` and `since`, `top`, `diff`, a memory `update`, `pause` and `unpause`, `resize` of a container without a TTY, `get_registry_data` and `images.search`.

**Native, Apple Container 1.7.1:** `nativeTestcontainersPython` passed in 61 s on a private gateway (`15 passed`), and no container, network or volume was left. In `test_ryuk_reaps_a_killed_session`, Ryuk 0.8.1 removed the killed session's container and network after its 10-second reconnection timeout, then exited and was removed itself.

## Streamed responses are chunked (2026-11-17)

**What failed:** with the Docker SDK for Python 7.2.0, `client.events(decode=True)` never yielded an event, and `client.api.pull("alpine", tag="3.22", stream=True, decode=True)` raised `JSONDecodeError: Extra data: line 2 column 1`. Decoded build and stats streams take the same path.

**Why:** docker-py's `_stream_helper` reads a response piece by piece only if `response.raw._fp.chunked`. Otherwise it assumes that "we probably encountered an error immediately", waits for the whole body, and parses it as one JSON value. DockAir's streamed responses had neither `Transfer-Encoding` nor `Content-Length`; they ended when the connection closed. The encoder's automatic framing has been off since the Dockerode work, because raw exec and attach streams must carry no framing.

**Moby v26.1.0:** Go's `net/http` server chunks an HTTP/1.1 response whose length it does not know.

**Fix:** a streamed response to an HTTP/1.1 request other than `HEAD` now sets `Transfer-Encoding: chunked`, and SwiftNIO's encoder chunks each write and sends the final empty chunk. An HTTP/1.0 request still gets a body that ends with the connection. Responses of known size and raw exec and attach streams are unchanged, and every response still sends `Connection: close`.

**Ordering:** a chunked client stops waiting at the final chunk, not at the close. The stream closure owns what a request staged, so the handler now releases it before it writes that chunk. `legacyLoadResolvesASymlinkOnlyToARegularFileInsideTheArchive` found the gap: in a debug build, a `docker load` workspace was still on disk when curl returned.

**Tests:**
- `streamedResponsesAreChunkedForHTTP11` (over a raw socket: an HTTP/1.1 log request is chunked and decodes to the one frame, an HTTP/1.0 request gets the frame and a close, and `/_ping` keeps its `Content-Length`).
- The existing curl, Docker CLI and Node client tests read the chunked streams unchanged.
- Without the header, the framing test fails.

**Native, Apple Container 1.7.1:** `test_decoded_pull_progress` and `test_live_events_and_stats` pass. The clients that were already verified read the chunked streams unchanged: Phase 2 passed (14 native cases and both profile checks), and so did `nativeTestcontainersNode`, `nativeTestcontainersRyuk`, `nativeTestcontainersModules`, `nativeTestcontainersGo` (144 s) and `nativeTestcontainersJava` (81 s).

## Followed logs end when the container is removed (2026-11-17)

**What failed:** with the Docker SDK for Python 7.2.0, `client.containers.run("alpine:3.22", "echo hello-run", remove=True)` returned `b'hello-run\nDockAir: notFound: "get failed: container dockair-9cfb49bd80a3 not found"\n'`.

**Why:** a foreground `containers.run` opens `logs(stream=True, follow=True)`, waits for the exit, removes the container, and only then reads the stream. DockAir's follow loop asks the runtime for the container's state each time it reaches the end of the log. The container was gone by then, and the lookup error went into the stream as a stderr frame.

**Moby v26.1.0:** a followed log ends when the container stops.

**Fix:** a `404` from that state lookup counts as stopped. The loop drains what is left of the open log and ends without a diagnostic.

**Tests:** `followedLogsEndQuietlyWhenTheContainerIsRemoved` (curl follows a running container's log, the container is force-removed, and curl exits 0 with the log frame alone). With the lookup error thrown again, it fails on the extra frame.

**Native, Apple Container 1.7.1:** `test_foreground_run_returns_only_the_output` gets exactly `b"hello-run\n"`, and a run that exits 4 raises `ContainerError`.

## docker-py exec `Container` (2026-11-17)

**What failed:** Testcontainers for Python's `container.exec(...)` returned `501 does not support option Container`.

**Request:** docker-py 7.2.0's `exec_create` sends `{"Container":"<path ID>","User":"","Privileged":false,"Tty":false,"AttachStdin":false,"AttachStdout":true,"AttachStderr":true,"Cmd":[…],"Env":null}`.

**Moby v26.1.0:** the JSON decoder ignores unknown fields.

**Fix:** `Container` follows the rule docker-java's `containerId` already had. It is accepted when it names the path's container, by name or ID, and is removed from the stored exec. A different or unknown container returns `400`.

**Tests:** `execCreateAcceptsABodyCopyOfTheSameContainer` runs the former `containerId` test for both keys. With `Container` not allowed, its `Container` case fails.

**Native, Apple Container 1.7.1:** the nginx exec returns exit code 3 with both streams' text, and the PostgreSQL module's `psql` readiness exec passes.

## Stderr-only log requests return nothing (2026-11-17)

**What failed:** every Testcontainers for Python log wait failed with `501 does not support stderr-only filtering; Apple Container logs combine stdout and stderr`.

**Requests:** `DockerContainer.get_logs()` returns `(logs(stderr=False), logs(stdout=False))`, so it sends two requests. The second is `GET /containers/<id>/logs?stderr=1&stdout=0&timestamps=0&follow=0&tail=all`. `LogMessageWaitStrategy` calls it on every poll, and the MySQL, MongoDB and Kafka modules wait on logs.

**Apple 1.7.1:** a container's stdout and stderr go to one `stdio.log`. DockAir frames all of it as stdout.

**Decision:** a stderr-only request returns `200` with no frames. It is read to its end, or followed until the container stops, without output. Across the two requests each log byte is then reported once, as stdout, which is what a request for both streams already returned.

**Limit:** stderr is still not available on its own. `LogMessageWaitStrategy(..., predicate_streams_and=True)`, which needs the text on both streams, never matches. Stderr-only attach is still refused.

**Tests:** `stderrOnlyLogsAreEmptyBecauseTheWholeLogIsStdout` (through curl: three stdout or both-stream queries return the one stdout frame, and three stderr-only queries, docker-py's among them, return `200` with an empty body). With the refusal restored, it fails.

**Native, Apple Container 1.7.1:** the nginx, MySQL, MongoDB and Kafka log waits pass. `test_exit_code_and_streams` finds both lines in `stdout + stderr`.

## Tar archives as Python's tarfile writes them (2026-11-17)

**What failed:**
- `with_copy_into_container(b"…", "/usr/share/nginx/html/proof.txt")` returned `400 archive paths must be relative`. Testcontainers builds `tarfile.TarInfo(name=destination)` and uploads it to `path=/`. tarfile keeps the leading slash of a name given to `TarInfo`; only `add` and `gettarinfo` strip it.
- The Kafka module's start script returned `400 truncated tar archive`. Its `create_file` calls `put_archive` inside the `with tarfile.TarFile(…)` block, before closing the archive writes the two end-of-archive blocks. The body is a PAX header (the modification time is a float), the file's header and its data.

**Moby v26.1.0:**
- `pkg/archive`'s `Unpack` cleans each name and joins it under the destination (`filepath.Join(dest, hdr.Name)`), and refuses only a result outside it.
- Go's `archive/tar` `readHeader` treats a stream that ends on a header boundary as the end of the archive ("EOF is okay here").

**Fix:** the tar reader behind container uploads, build contexts and image loads now does both:
- Leading slashes are dropped from entry names, so the entry lands under the destination.
- An archive that ends exactly on an entry boundary is complete, if it has at least one entry.

**Still refused (`400`):** an empty body, an entry cut short, and trailing bytes that are not a whole block. `..` is refused in every position; Moby would accept `/../name` as `name`.

**Tests:**
- `tarEntriesWithAbsoluteNamesStayInsideTheDestination` and `tarWithoutEndOfArchiveBlocksIsComplete` (the reader, with five truncated bodies).
- `archiveUploadAcceptsPythonTarfileArchives` (an upload of `/usr/local/tc-start.sh` to `path=/` with no end blocks is staged as `./usr/local/tc-start.sh`).
- `tarRejectsTraversalLinksDuplicatesAndOversize` now lists `/../escape` in place of `/escape`.
- Undoing either part fails its reader test and the upload test.

**Native, Apple Container 1.7.1:** nginx serves the file copied in before start, bytes and a directory are copied in afterwards, and Kafka's start script reaches `confluentinc/cp-kafka:7.9.2`.

## Boolean query values as Moby reads them (2026-11-17)

**What failed:** when the Python interpreter exits, Testcontainers removes Ryuk with `container.remove(force=True, v=True)`. It failed with `409 … container testcontainers-ryuk-<session> is running and can not be deleted`.

**Request:** `DELETE /containers/<id>?v=True&link=False&force=True`. docker-py passes Python booleans to `requests`, which writes them as `True` and `False`. It does so for container removal (`v`, `link`, `force`), image removal (`force`, `noprune`) and classic builds (`q`, `nocache`, `rm`, `forcerm`, `pull`). DockAir read only `true` and `1` as true, so `force=True` and `v=True` were both false.

**Moby v26.1.0:** `httputils.BoolValue` (`api/server/httputils/form.go`) trims and lowercases the value. Empty, `0`, `no`, `false` and `none` are false; anything else is true.

**Fix:** `Request.flag` follows `BoolValue`. It reads `all` for container lists, `force`, `v` and `link` for container removal, `force` for image removal, the attach and log stream selectors, `follow`, and `q`, `nocache` and `pull` for classic builds. The unsupported log options `timestamps` and `details` are read the same way, so `timestamps=False` is no longer refused. Values such as `yes` or `2` were false before and are now true, as in Moby.

**Tests:**
- `queryFlagsFollowMobysBoolValue` (eight true and nine false spellings).
- `dockerPyBooleansForceTheRemovalOfARunningContainer` (`force=False` on a running container returns `409` without a forced delete; docker-py's `v=True&link=False&force=True` returns `204` with one; logs accept `timestamps=False&details=False` and still return `501` for `timestamps=True`).
- With the old rule, both fail.

**Native, Apple Container 1.7.1:** `nativeTestcontainersPython` ends with no container, network or volume left in its gateway.

## A missing image is named as Moby names it (2026-11-17)

**What failed:** every Testcontainers for Python test failed while creating Ryuk: `docker.errors.NotFound: 404 … ("notFound: "image testcontainers/ryuk:0.8.1 (docker.io/testcontainers/ryuk:0.8.1) not found locally; you may wish to pull it with `container image pull testcontainers/ryuk:0.8.1`"")`.

**Why:** Testcontainers' `DockerClient.create` calls `images.get(image)` and pulls on `ImageNotFound`. docker-py 7.2.0 raises `ImageNotFound` only for a `404` whose message contains `no such image` or one of three registry phrases (`create_api_error_from_http_exception` in `docker/errors.py`). Any other `404` is `NotFound`, which nothing catches. `containers.run` depends on the same rule for its pull and retry. The Docker CLI pulls on any `404`, so it never showed this.

**Moby v26.1.0:** `ErrImageDoesNotExist` in `daemon/images/image.go` prints `No such image: ` and the familiar name with its default tag (`reference.FamiliarString(reference.TagNameOnly(ref))`).

**Fix:** the native image lookup turns Apple's `notFound` into `404 No such image: <name>`, with the name spelled the same way. Inspect, create, history and the other lookups by name share it.

**Tests:** `missingImageIsNamedAsMobyNamesIt` (seven references, such as `alpine` to `alpine:latest` and `docker.io/testcontainers/ryuk` to `testcontainers/ryuk:latest`).

**Native, Apple Container 1.7.1:** `test_missing_image_raises_image_not_found` gets `ImageNotFound` from both `images.get` and `containers.create`, and the client pulled Ryuk and every other image itself.

## Real-world Compose stacks (2026-11-16)

**Scope:** seven official self-hosting compose files on Apple Container 1.7.1 through a scratch gateway: Immich v3.4.1, Paperless-ngx (4610171), Mattermost (12bbeda), Supabase (e709326), Plausible CE (ec6c4da), Authentik 2026.8.5 and n8n (1f1d745). Each ran with `up -d --wait`, an HTTP probe, then `down -v`. [COMPOSE.md](COMPOSE.md#real-world-stacks-2026-11-16) has the table.

**First pass:** none of the seven came up.

**Fixed along the way**, each in its own entry: `ulimits`, `-v` `:z`/`:Z`, bare environment names, `no-new-privileges` with a warning, named volumes at the image's `WORKDIR`, ext4 disks for new database bind folders (with the image directory's owner, and with `PGDATA` as a database path).

**Final pass:**
- Immich, Paperless-ngx, Mattermost and Supabase pass.
- In the original stock configuration, ClickHouse could not change the owner of its Plausible log volume, and the Authentik worker could not change the owner of its bind directories. Follow-up tests passed with an ext4 log volume for Plausible and an ownership-aware guest for Authentik. [Plausible results](#plausible-analytics-on-stock-apple-container) · [Authentik results](#authentik-and-linux-ownership-across-two-vms)
- n8n fails at the pull, on Apple's cross-domain registry-authentication policy.

**Not reproduced:** one Paperless run failed `db` name resolution for its whole wait, after other stacks' networks had come and gone. Every later run passed, including through the harness alone.

## The image's PGDATA counts as a database path (2026-11-16)

**What failed:** Supabase's database (`supabase/postgres:17.6.1.136`, `./volumes/db/data:/var/lib/postgresql/data:Z`) still restarted after `8214938`, and its folder stayed empty. The image declares no `VOLUME`, but its environment sets `PGDATA=/var/lib/postgresql/data`.

**Fix:** `imageDataPaths` adds an absolute `PGDATA` from the image's environment to its `VOLUME` paths. The ext4 rules for new bind folders and unconfigured named volumes both use it; nothing else does.

**Tests:**
- `pgdataCountsAsAnImageDataPath`.
- `pgdataBindMountDockerClient` (Docker CLI: a fixture image with only `PGDATA` gets an ext4 disk in a new `:Z` bind folder).
- Passing only the `VOLUME` paths again fails the CLI test.

## New database bind disks take the image directory's owner (2026-11-16)

**What failed:** with `8214938`, Mattermost's Postgres 18 started on its bind-mounted folder, but the app exited with `failed to load configuration: could not create config file: open /mattermost/config/config.json: permission denied`. The image declares `/mattermost/config` (and its other app folders) as `VOLUME`s owned by `mattermost` (uid 2000) and runs as that user. The empty bind folder therefore became an ext4 disk whose root is `root:root 0755`. A plain VirtioFS share would have let any user write there.

**Fix:**
- A newly formatted bind disk is marked pristine. After the native create, copy-up writes only its root: the owner, mode and times of the image's directory at the mount path. Image content is never copied into a bind, as in Moby.
- Pristine marks are cleared after the create, so a later container reuses the disk unchanged. A target the image lacks keeps the default root.

**Tests:**
- `databaseBindDiskTakesTheImageDirectoryOwnerDockerClient` (fixture rootfs with `/var/lib/db` at `999:998 0700`: the new disk's root matches, holds no other entry, and is no longer pristine).
- Without the pristine mark, it and the native test fail.

**Native, Apple Container 1.7.1:** `nativeBindDiskIsWritableByTheImageUser` ran `redis:7.4-alpine` as `--user 999` with a new bind folder at its `VOLUME` `/data`; it created a file and reported `999 755`. `nativeDatabaseBindMount` still passes.

## Database data on bind mounts uses an ext4 disk in the folder (2026-11-16)

**What failed:** three of seven official stacks keep PostgreSQL data on a bind mount:
- Immich v3.4.1: `${DB_DATA_LOCATION}:/var/lib/postgresql/data`, which failed with `chmod: changing permissions of '/var/lib/postgresql/data': Operation not permitted`.
- Supabase at e709326: `./volumes/db/data:/var/lib/postgresql/data:Z`; the database restarted forever.
- Mattermost at 12bbeda: `./volumes/db/var/lib/postgresql/data:/var/lib/postgresql`.

A bind mount is a Virtualization.framework VirtioFS share. It shows files as root-owned, refuses `chown`/`chmod` on its root, and has no ownership emulation or subpath option, so PostgreSQL cannot own its data directory.

**Decision (the user's):** a bind mount qualifies when its target overlaps an image `VOLUME` path (at, under or above it) and its source folder is new, empty (apart from `.DS_Store`) or holds only DockAir's disk. For such a bind, DockAir formats a sparse 64 GiB ext4 disk at `<folder>/.dockair-volume.ext4` and mounts it.

**Fix:**
- The disk is checked as named ext4 disks are: a regular file you own, with a single link and no symlink. It is reused on later runs.
- Its path is the mount's name, so the existing check allows one running container per disk, even across two containers binding the same folder.
- Inspect reports the folder as the bind's `Source`.
- A folder holding any other file stays a plain bind mount, so nothing is ever hidden.

**Tests:**
- `databaseBindMountsBecomeExt4WhenTheirFolderIsNewOrEmpty`: a created folder, then the same disk reused (same inode); a target above the `VOLUME`, one below a declared parent (postgres 18), and a `.DS_Store`-only folder; a folder holding `PG_VERSION` and an `/app` bind stay plain; a disk replaced by a symlink is refused.
- `databaseBindMountDockerClient` (Docker CLI: inspect shows `bind <folder>`, and the disk exists).
- Without the conversion, all three tests fail. The native one times out with PostgreSQL never ready, which reproduces the original failure.

**Native, Apple Container 1.7.1:** `nativeDatabaseBindMount` ran `postgres:17.6-alpine` with `-v <tmp>/postgres:/var/lib/postgresql/data`, created and filled a table, and removed the container. A second container on the same folder read the row back. The folder then held only `.dockair-volume.ext4`.

## Named volumes at the image's WORKDIR become ext4 (2026-11-16)

**What failed:** Paperless-ngx's broker (`docker-compose.postgres-tika.yml` at 4610171, `valkey/valkey:9-alpine` with `redisdata:/data`) restarted forever with `chown: .: Operation not permitted`. The image declares no `VOLUME` (`Config.Volumes` is null), only `WORKDIR /data`, so the unconfigured named volume stayed a shared host directory. Its entrypoint runs `chown` on `/data`, the share's root, which VirtioFS refuses.

**Decision (the user's):** keep the rule (ext4 at or under an image `VOLUME`), and also choose ext4 when the mount target is exactly the image's own `WORKDIR` (not a run-time override, and never `/`). Such a volume can be used by one running container at a time, as other ext4 volumes.

**Tests:**
- `undecidedVolumesBecomeExt4AtTheImageWorkingDirectory` (`/data` with `WORKDIR /data/` is ext4; `/data/cache` below it, or no `WORKDIR`, stays a directory).
- `workingDirectoryVolumeDockerClient` (Docker CLI: a fixture image with `WORKDIR /data`; `docker volume inspect` then shows `{"size":"64G","type":"ext4"}`).
- Without the rule, all three tests including the native one fail.

**Native, Apple Container 1.7.1:** `nativeWorkingDirectoryVolume` ran `valkey/valkey:9-alpine` with an unconfigured named volume at `/data`. `valkey-cli ping` answered `PONG`, and `/data` is owned by `valkey`.

## `no-new-privileges` accepted with a warning (2026-11-16)

**What failed:** Mattermost's compose file (`mattermost/docker` at 12bbeda) sets `security_opt: no-new-privileges:true` on both services, and DockAir returned `501 does not support option SecurityOpt`.

**Moby v26.1.0:** `parseSecurityOpt` (`daemon/daemon_unix.go`) accepts bare `no-new-privileges`, or `no-new-privileges` with `=` (or the deprecated `:`) and a `strconv.ParseBool` value. An unparsable value is `invalid --security-opt 2`.

**Apple 1.7.1:** a guest process reports `NoNewPrivs: 0`. `ContainerizationOCI.Process.noNewPrivileges` exists, but Apple Container's `ProcessConfiguration` has no field for it, so DockAir cannot set it.

**Decision (the user's):** accept, warn and document. An enabled option adds the create warning `Apple Container 1.7.1 does not enforce no-new-privileges; setuid programs can still gain privileges inside this container's VM`, which the Docker CLI prints. Seccomp, AppArmor and label options still return `501`.

**Tests:**
- `noNewPrivilegesFollowsMobyParsing` (bare, `:true`, `=1`, `=false`, a later `=false` overriding, and refused other options and values).
- `noNewPrivilegesDockerClient` (the CLI prints the warning for `:true`, prints none for `=false`, and `seccomp=unconfined` fails).
- Without the warning, the CLI test fails.
- A stale assertion that a bare env name is rejected was corrected in the bare-environment commit.

## Bare environment names unset the variable (2026-11-16)

**What failed:** after `ulimits`, Plausible stopped at `environment entries must use NAME=value; host environment inheritance is not supported`. Its compose file lists about two dozen optional variables as `- TOTP_VAULT_KEY` and so on, and Compose sends an unset one as a bare `NAME`.

**Moby v26.1.0:**
- `merge` keeps the bare name in `Config.Env` and skips the image's value for it.
- At start, `container.ReplaceOrAppendEnvValues` (`container/env.go`) treats a value without `=` as "removed/unset", for the process and for exec environments.

**Why DockAir refused it:** Apple's flag parser fills in a bare name from the calling process's environment. The gateway must never pass its own environment into a container.

**Fix:**
- Bare names are accepted.
- `mergeImageConfig` drops the image's value and keeps the bare name, so inspect matches Moby.
- The native create receives only `NAME=value` entries, and an exec's bare name removes the variable without appending anything.
- Empty entries, a leading `=` and NUL still return `400`.

**Tests:**
- `bareEnvironmentNamesUnsetLikeMoby`: image `A=1 B=2` plus `B C=3` gives `A=1 C=3 B`.
- `bareEnvironmentDockerClient` (Docker CLI `-e NAME` for an unset NAME).
- `nativeBareEnvironmentIsUnset` sets `DOCKAIR_HOST_SECRET=leaked` in the gateway process. A container started with `-e DOCKAIR_HOST_SECRET -e KEPT=yes` prints `unset yes`, and `docker exec -e KEPT -e DOCKAIR_HOST_SECRET` prints `unset unset`.
- The old validation fails the CLI test. Passing bare names to Apple fails the native test, whose container then never printed.

## `-v` SELinux relabel modes `z` and `Z` (2026-11-16)

**What failed:** Supabase's self-hosted stack (`supabase/docker` at e709326) stopped at `does not support mount option rw,Z`. It mounts its database scripts with `:Z`. DockAir accepted only a single `ro` or `rw`.

**Moby v26.1.0:** `ParseMountRaw` takes a comma list of modes: one of `ro`/`rw` and one SELinux label mode (`z` shared, `Z` private), among others. The relabel runs only when SELinux is enabled.

**Apple 1.7.1 guest:** `/sys/kernel/security/lsm` and `/sys/fs/selinux` are absent, so there is no SELinux to relabel for.

**Fix:** the third field of a `-v` mount is parsed as Moby's comma list. At most one of `ro`/`rw` and at most one of `z`/`Z` are allowed; `z`/`Z` are accepted and ignored. Propagation and consistency modes still return `501`.

**Tests:**
- `bindOptionsAcceptSELinuxRelabelModes`: `rw,Z`, `z`, `ro,z` and `Z,ro` are accepted with the right access; `rw,ro`, `z,Z`, `rw,shared`, `cached` and an empty option are refused.
- `bindRelabelDockerClient` (Docker CLI `-v DIR:/scripts:rw,Z`).
- Accepting only `ro`/`rw` again fails both.

## `--ulimit` and Compose `ulimits` (2026-11-16)

**What failed:** in the real-world Compose sweep, Plausible Community Edition (`community-edition` at ec6c4da) stopped at `DockAir 0.21.0 does not support option Ulimits`. Its ClickHouse service sets `ulimits: nofile: 262144`.

**Moby v26.1.0:** `HostConfig.Ulimits` is a list of `{"Name", "Soft", "Hard"}`, with -1 for unlimited, applied as process rlimits.

**Apple 1.7.1:** `Flags.Process.ulimits` takes `<type>=<soft>[:<hard>]` strings, `unlimited` included. `Parser.rlimits` knows `core`, `cpu`, `data`, `fsize`, `locks`, `memlock`, `msgqueue`, `nice`, `nofile`, `nproc`, `rss`, `rtprio`, `rttime`, `sigpending` and `stack`. It does not know Docker's `as`.

**Fix:** `nativeUlimits` validates each entry and passes `<name>=<soft>:<hard>` to Apple:
- -1 becomes `unlimited`.
- `as` returns `501`.
- An empty name, a value below -1, soft above hard and duplicate names return `400`.

**Tests:**
- `ulimitsBecomeAppleRlimitFlags`.
- `ulimitDockerClient` (Docker CLI `--ulimit nofile=1024:2048 --ulimit nproc=-1`). The CLI itself rejects `as` before any request.
- Passing no ulimits to Apple fails the CLI and native tests; dropping `Ulimits` from the accepted fields fails the CLI test.

**Native, Apple Container 1.7.1:** `nativeUlimits` ran `docker run --ulimit nofile=4096:8192 alpine sh -c 'ulimit -Sn; ulimit -Hn'` and printed `4096` and `8192`.

## Copy-up keeps extended attributes on ext4 volumes (2026-11-16)

**Gap:** copy-up (`597c502`) skipped extended attributes, so a file capability such as `ping`'s `cap_net_raw+ep`, `user.*` attributes and ACLs were lost in a new volume. Moby's `copyExistingContents` uses continuity's `fs.CopyDir`, which copies them.

**Apple 0.54.0:** `EXT4.Formatter.create(..., xattrs:)` writes attributes inline in the inode's 96 spare bytes, or in an attribute block. `EXT4Reader` decodes them only inside `export`, into `ExtendedAttribute` values whose fields are internal.

**Fix:**
- `ImageTree` parses each inode's attributes itself. Inline attributes follow the `0xEA020000` magic in `inlineXattrs`; block attributes follow the 32-byte block header.
- Each entry is the name length, the name index (names come from Apple's public `decompressName`), the value offset and size, then the padded name. Four zero bytes end the list.
- Bounds are checked, `system.data` is dropped, and values in a separate inode return `501`.
- `populateLinuxVolume` passes the attributes to `Formatter.create` for directories, files and symlinks.
- **Not covered:** the volume's top directory keeps its owner and mode but not its attributes, because the formatter's replace path for the existing root sets only mode and owners, and there is no public setter. Host-directory volumes get none.

**Tests:**
- `copyUpReadsAnImageSubtreeWithOwnersLinksAndHardlinks` reads a directory attribute, and a file's 20-byte `security.capability` with a 200-byte block-stored `user.block`.
- `copyUpPopulatesExt4VolumesWithOwnersAndHostVolumesWithModes` reads them back from the new volume, with the root's empty set recorded.
- `extendedAttributeParserRejectsMalformedBuffers`.
- Dropping the file attributes fails the unit and native tests.

**Native, Apple Container 1.7.1:** `nativeCopyUpKeepsExtendedAttributes` imported a root filesystem whose `/data` entries carry PAX `SCHILY.xattr` records, then created a container with an ext4 volume at `/data`. The volume disk, read on the host, has `user.dockair` on `nested`, and `user.dockair` plus the capability bytes on `nested/ping`, so Apple's unpacker and copy-up both kept them.

## Buildx's silent docker-container fallback is refused (2026-11-16)

**Why:** with `--privileged` accepted (`d1093ff`), a `/grpc` failure no longer stopped Buildx's fallback builder. It would start without telling anyone, with a cold cache, a growing disk, and an `unless-stopped` restart at every gateway start, while hiding why Apple's builder was down.

**What Buildx creates (reproduced):** Docker CLI 29 with Buildx 0.39.0, bootstrapping against a fixture gateway whose builder is `stopping` (`/grpc` returns `503`), created:
- `buildx_buildkit_default` from `moby/buildkit:buildx-stable-1`;
- `Privileged: true`, `RestartPolicy: unless-stopped`;
- a `Mounts` volume `buildx_buildkit_default_state` at `/var/lib/buildkit`.

`docker buildx create --driver docker-container` names its node `buildx_buildkit_<name>0`.

**Fix:**
- Creating `buildx_buildkit_default` from a `moby/buildkit` image returns `503` before image resolution or volume creation. The message says that Buildx fell back because Apple's builder is unavailable and names the reason `BuildKitStarter` last recorded. It suggests `container builder start`, or a deliberate `docker buildx create --driver docker-container`.
- `BuildKitStarter.lastFailure` is cleared on success.

**Tests:**
- `buildxFallbackBuilderIsRefusedWithTheReasonDockerClient` (real Buildx: the bootstrap fails with the reason `native BuildKit builder is stopping`; no container or volume exists; `buildx_buildkit_mine0` from `moby/buildkit` and `buildx_buildkit_default` from `alpine` are still created).
- `buildKitStarterRemembersWhyTheBuilderLastFailed`.
- With the refusal disabled, the Buildx test fails.

**Native, Apple Container 1.7.1:**
- `docker create --name buildx_buildkit_default --privileged moby/buildkit:buildx-stable-1` printed the refusal.
- No image was pulled: 28 before and after, because the error is not a missing image. No container or volume was created.
- `docker buildx inspect` then showed `Driver: docker`, `Status: running`, on Apple's builder.

## Image delete follows Moby's reference rules (2026-11-16)

**What failed:**
- `DELETE /images/<ID>` resolved the ID to one store reference and untagged only that one. An image with several names kept the rest and stayed on disk.
- The response was a single `Untagged` with the caller's string and never `Deleted`.
- Any container using the image blocked deletion unless forced, however the image was named.

**Moby v26.1.0** (`daemon/images/image_delete.go`):
- **By name:** a lone name in use returns `409 conflict: unable to remove repository reference "<name>" (must force) - container <id> is using its referenced image <id>`. Otherwise the name is untagged. A repository's last tag also takes that repository's digest references. If names remain, that's the end. With the last name gone, the image is deleted unless a container still uses it: a running one always keeps it, a stopped one keeps it unless forced.
- **By ID:** a running container returns `409 ... (cannot be forced) - image is being used by running container <id>`. Without force, names spanning repositories (`isSingleReference`) return `... (must be forced) - image is referenced in multiple repositories`, and a stopped container returns `... being used by stopped container <id>`. Otherwise every name is untagged and the image deleted.
- Records are `Untagged: <FamiliarString>`, then `Deleted: <ID>`.

**Fix:** `removeImage` implements those rules over Apple's store groups:
- Names are untagged with `untagImage`, as prune does, without garbage collection; content is still reclaimed by prune, as before.
- DockAir's internal names for untagged imports and commits (bare `sha256:` names and `dockair.invalid/committed@…`) are untagged silently. Digest references are reported as names, as in Moby.
- With the last name gone and a container still using the image, Moby keeps it dangling. Apple drops it from the store; the response matches Moby's (no `Deleted`).

**Tests:**
- `imageDeleteFollowsMobyReferenceAndIDRules`: two tags of one repository, a tag plus its digest reference, stopped and running users by name and by ID, an untagged import, and a missing name.
- `singleReferenceMatchesMoby`.
- `imageDeleteDockerClient` (Docker CLI: `docker rmi <ID>` is refused with Moby's message; `docker rmi -f <ID>` prints `Untagged: app:1`, `Untagged: app:2`, `Deleted: sha256:…`).
- With the multiple-repositories check removed, both delete tests fail.

**Native, Apple Container 1.7.1:** on a throwaway imported image with two tags:
- `docker rmi <ID>` printed `conflict: unable to delete b0fcc0621eb9 (must be forced) - image is referenced in multiple repositories`.
- `docker rmi <name>` untagged only that name.
- `docker rmi -f <ID>` untagged both names and reported `Deleted`, leaving no reference.

## Testcontainers for Java 2.0.5 (2026-11-16)

**Scope:** `examples/testcontainers-java` has 11 JUnit tests: a generic nginx flow, network aliases, a Dockerfile build, reuse, PostgreSQL (direct and through a `jdbc:tc:` URL), MySQL, MongoDB, Redis, `KafkaContainer` and `ConfluentKafkaContainer`. Testcontainers runs with its defaults, including privileged Ryuk, and only reuse enabled. The table in [TESTCONTAINERS.md](TESTCONTAINERS.md#testcontainers-for-java) lists what each checks.

**Fixes it needed**, each in its own entry below: the Docker Engine version, Moby's final pull status, Moby's final classic-build lines, docker-java's exec `containerId`, and `--privileged`.

**Native, Apple Container 1.7.1:** `nativeTestcontainersJava` passed in 91 s on a private gateway (`Tests run: 11, Failures: 0, Errors: 0, Skipped: 0`). Ryuk then removed every container and network the session had created. The example's `mvnw` (wrapper 3.3.4, `only-script`) fetched Maven 3.9.16, which it checked against the pinned SHA-256.

## `--privileged` as every capability inside the VM (2026-11-16)

**What failed:** Testcontainers for Java 2.0.5 starts Ryuk with `Privileged: true` by default (`ryuk.container.privileged` defaults to `true` in `TestcontainersConfiguration`). DockAir returned `501 does not support privileged containers`, so every test failed unless the user set `TESTCONTAINERS_RYUK_CONTAINER_PRIVILEGED=false`.

**Moby v26.1.0:** a privileged container gets every capability, and `caps.TweakCapabilities` ignores CapAdd and CapDrop. It also gets the host's devices and no seccomp or AppArmor profile.

**Apple 1.7.1:** `ContainerConfiguration.capAdd` accepts `ALL`, as Apple's own builder uses. Natively, `--cap-add ALL` already gave `CapEff 000001ffffffffff`, a working `mount`, `Seccomp: 0`, and only the VM's own devices (`vda`, `vsock`, `loop*`). So refusing `--privileged` protected nothing that `--cap-add ALL` did not already allow.

**Decision (the user's):** map `Privileged` to `capAdd: ["ALL"]` with no drops. Inspect still reports `Privileged: true`. Privileged exec remains unsupported.

**Side effect:** when Buildx cannot reach `/grpc` (a stopped builder with SSH forwarding, or a stopping builder), its silent `docker-container` fallback no longer fails on the privileged check, and can start `moby/buildkit` in its own VM. This is not verified.

**Tests:**
- `privilegedContainersGetEveryCapabilityInTheirVM` (the capability mapping, and `validateCreate` accepting it).
- `privilegedDockerClient` (Docker CLI `create --privileged`; inspect shows `true`).
- `nativePrivilegedContainer`: `--privileged --cap-drop ALL` reports the full capability set and mounts a tmpfs, and an ordinary container cannot mount.
- Two older tests that used `Privileged` as their rejected example now use other options.
- Restoring the refusal fails the CLI test; dropping the mapping fails the native test.

## docker-java exec `containerId` (2026-11-16)

**What failed:** every Testcontainers for Java port wait failed after about 2.5 seconds with `Timed out waiting for container port to open`, although the external check passed in 3 ms. A logging proxy showed the internal check's exec create returning `501 does not support option containerId`.

**Request:** docker-java 3.7.1 sent `{"containerId":"<path ID>","AttachStdin":null,"AttachStdout":true,"AttachStderr":true,"Tty":null,"Privileged":null,"User":null,"Cmd":[…],"Env":null,"WorkingDir":null}`.

**Moby v26.1.0:** the JSON decoder ignores unknown fields.

**Fix:** `containerId` is accepted when it names the path's container, by name or ID, and is removed from the stored exec. A different or unknown container returns `400`. DockAir already treated `null` fields as absent.

**Tests:** `execCreateAcceptsDockerJavaContainerIdForTheSameContainer` (that exact body by ID, by name and mixed returns `201` and stores no `containerId`; another container's ID or an unknown name returns `400`). With `containerId` not allowed, it fails.

**Native, Apple Container 1.7.1:** Testcontainers for Java's listening-port waits pass, including the internal `/proc/net/tcp` loop.

## Pull final status (2026-11-16)

**What failed:** Testcontainers for Java failed every pull with `Could not pull image: Downloaded nginx:1.27-alpine`. docker-java 3.7.1's `PullImageResultCallback` requires the last status to contain one of these:
- `Image is up to date`
- `Downloaded newer image`
- `Download complete`
- `Already exists`, `: downloaded`, or the legacy-registry notice

**Moby v26.1.0:** `daemon/containerd/image_pull.go` compares the reference's digest before and after the pull, then writes `Status: Downloaded newer image for <FamiliarString>` or `Status: Image is up to date for <FamiliarString>`. `distribution/pull_v2.go` uses the same wording.

**Fix:** DockAir reads the reference's digest before and after the native pull and ends with the matching Moby line, naming the image in Docker's short form.

**Tests:**
- `pullFinalStatusDockerClient` (Docker CLI: an unchanged image is up to date, and a pull that moves the reference downloads a newer image).
- The two existing pull tests now expect Moby's line.
- With the old line restored, the CLI test fails.

**Native, Apple Container 1.7.1:** Testcontainers for Java pulled `nginx:1.27-alpine`, the database images and both Kafka images.

## Classic build final lines (2026-11-16)

**What failed:** Testcontainers for Java's `ImageFromDockerfile` reported `Could not build image`. The build succeeded and DockAir sent the `aux` image ID, but docker-java 3.7.1's `BuildResponseItem.isBuildSuccessIndicated` reads only `stream` lines: one containing `Successfully built`, or one starting with `sha256:`.

**Moby v26.1.0:**
- The classic builder emits the aux ID.
- `api/server/backend/build/backend.go` then prints `Successfully built <stringid.TruncateID>`, and `tag.go` prints `Successfully tagged <FamiliarString>` for each tag, with `:latest` added.
- With `q=1`, `build_routes.go` prints only the image ID.

**Fix:** after the aux ID, a tagged build prints those lines. A quiet build prints `<digest>\n` as its only stream line; progress stays withheld.

**Tests:**
- `classicBuildFinalStatusDockerClient` (Docker CLI with `DOCKER_BUILDKIT=0`: `-t localhost/testcontainers/proof -t proof:v1` gives a 12-hex `Successfully built` and both tagged lines, and `-q` prints the matching full ID).
- `quietClassicBuildsNeverPassQuietToApple` now expects exactly that one stream line.
- With the `Successfully built` line removed, the CLI test fails.

**Native, Apple Container 1.7.1:** Testcontainers for Java's Dockerfile build test passes.

## Docker Engine version in `/info` and `/version` (2026-11-16)

**What failed:** every Testcontainers for Java 2.0.5 test failed with `Docker server version should be at least 1.6.0`. `DockerClientFactory` compares `/info` ServerVersion, and DockAir reported its own `0.21.0`.

**Moby v26.1.0:** `/version` Version and `/info` ServerVersion are both the engine release (`dockerversion.Version`). API 1.45 is Docker Engine 26.1.

**Fix:**
- `dockerEngineVersion = "26.1.0"` is reported in both fields and as an `Engine` component.
- DockAir stays identifiable: `Platform.Name` is `DockAir`, a `DockAir 0.21.0` component follows, `/info` keeps `Name: dockair` and `OperatingSystem: DockAir on macOS`, and the `Server` header and `/dockair/status` still give `0.21.0`.

**Tests:** `engineVersionDockerClient` (Docker CLI: `docker info` ServerVersion `26.1.0`; `docker version` `26.1.0 1.45 DockAir`, with components `Engine 26.1.0` and `DockAir 0.21.0`). With `/info` back on DockAir's version, it fails.

**Native, Apple Container 1.7.1:** Testcontainers for Java passed its version check and started containers.

## Manual five-stage IDE check on Apple Container 1.7.1 (2026-11-16)

**Why:** the manual editor check had last passed on DockAir 0.19 with Apple Container 1.3.1. The automated API soak passed earlier the same day; this repeats the operator-confirmed check.

**Setup:**
- `node examples/devcontainers/verify-ide.mjs prepare` with the defaults: 2 GiB, one vCPU, no timer flag, no init image override.
- Protocol 3, `bin/dockair` built from a4ae23f, stock 1.7.1 guest.
- VS Code 1.146.0 with Dev Containers 0.473.0, launched with the printed isolated-profile arguments.
- The operator ran each stage in the remote editor and confirmed a clean save before each `--editor-ready` checkpoint.

**Result:** `devcontainers-ide-ok: terminal, repeated editor saves, window reload, gateway reconnection and settled save; unchanged guest run`.

| Stage | Checkpoint (UTC) |
| --- | --- |
| `initial` (terminal proof plus first save) | 01:10:56 |
| `repeat` | 01:15:39 |
| `reload` (Developer: Reload Window) | 01:17:02 |
| `reconnect` (private gateway restarted at 01:17:11) | 01:17:49 |
| `settled` | 01:21:10 |

Every checkpoint matched host and guest contents exactly, found `.vscode-server` running, and kept the guest's native start time (01:08:19).

**One failed attempt:** the first `repeat` check (01:13:33) failed because the saved file lacked its final newline. My stage instruction had not repeated that requirement; it was not an editor or gateway fault. The operator added the newline and saved, and the same stage passed. The failure stays in the session as `lastFailure`.

## 15-minute IDE API soak on Apple Container 1.7.1 (2026-11-16)

**Why:** the soak had last passed with the 0.42.0 patched guest (DockAir 0.19, Apple Container 1.3.1), and was never re-run on the stock 1.6.0 or 1.7.1 guests.

**Run:**
- `DOCKAIR_IDE_MEMORY=512m DOCKAIR_IDE_TIMER_CONTROL=1 DOCKAIR_IDE_API_PROBE=1 node examples/devcontainers/verify-ide.mjs prepare`, then `verify-ide-api.mjs run` on that session.
- `bin/dockair` was built from 04a0daf, on the stock 1.7.1 guest with no `DOCKAIR_INIT_IMAGE`.
- The run shared the host with Swift release builds and testcontainers-go workloads on a separate gateway, so it was not an idle-host measurement.

**Result:** `devcontainers-ide-api-ok`.
- One client run (`5e726487…`), from activation at 23:36:43Z to completion at 23:52:00Z (916,639 ms).
- 37 documents and 37 files saved clean and read back.
- Two scheduled gateway outages, at save rounds 26 and 27, each recovered: inspection in 8,132 ms, a single exec write, a prompt missing-container error, and an unchanged native start time.
- Maximum operation time 8,210 ms (the save that waited across an outage), with 4 slow-operation warnings.
- The guest kept its native start time (23:36:26Z) throughout, at 512 MiB.

The runner removed its containers, named volumes, image tags and private gateway, and kept its profile and logs in `/private/tmp/dockair-ide-gdM6qu`. This is the automated API check; the manual five-stage editor check was not repeated.

## testcontainers-go 0.45.0 with Ryuk (2026-11-16)

**Scope:** `examples/testcontainers-go` has nine tests: a generic nginx flow, network aliases, a Dockerfile build, reuse, and the PostgreSQL, Redis, MySQL, MongoDB and Kafka modules. All run with the default Ryuk 0.14.0 reaper and no `TESTCONTAINERS_*` settings. The table in [TESTCONTAINERS.md](TESTCONTAINERS.md#testcontainers-go) lists what each checks.

**Fixes it needed**, each verified in its own entry below: container names over 63 characters, exit code 126 for an exec that cannot start, network labels with uppercase keys, name filters without the slash, and uploads into images without `tar`.

**Native, Apple Container 1.7.1:** `nativeTestcontainersGo` passed in 108 s on a private gateway. Ryuk then removed every container and network the session had created, itself included; Apple listed only the builder afterwards. Earlier runs against a scratch gateway gave the same results test by test.

## Uploads into running containers without tar (2026-11-16)

**What failed:** testcontainers-go's Kafka module (`confluentinc/confluent-local:7.5.0`) copies its starter script into the started container. The copy returned `501 archive transfer requires /bin/sh and GNU/BusyBox stat, find and tar`. The image is RHEL 8 UBI with `sh` and GNU `stat`, but no `find` or `tar`. `ubi9/ubi-minimal:9.6` (38 MB) has the same gap. `docker cp` into it printed `No such directory`, because the stat step demanded `tar` too.

**Moby v26.1.0:** extracts uploads on the host into the container's root filesystem, so the image needs no tools.

**Fix:**
- Stat needs only `stat`. Download still needs `find` and `tar`.
- The upload preflight prints `entries` when the image has no `tar` but has `cat`, `mkdir` and `chmod`.
- The gateway then writes each staged entry with its own root exec: `mkdir -p` for directories and missing parents, `cat` from stdin for files, then `chmod`, and `touch -m -d @SECONDS` where it works. Paths and modes are arguments, never shell source.
- `copyUIDGID` without `tar` returns `501`. Directory times become the copy time.

**Tests:**
- `archiveUploadWithoutTarWritesEachStagedEntry`: a directory, a file in it and a file under two implied parents give three entry execs with their modes, parents first, only files with stdin, no tar import, and `copyUIDGID` refused.
- `archiveUploadWithoutTarDockerClient` (Docker CLI `docker cp`).
- With the fallback disabled, both fail.

**Native, Apple Container 1.7.1:**
- `nativeDockerArchiveUploadWithoutTar` on UBI-minimal 9.6: a file whose name contains a quote and `$(…)` arrives as `751 0:0 1700000000`, a directory tree keeps `640`, nothing is injected, and a download fails with the `find and tar` message.
- `nativeDockerArchiveCopy` (Alpine, tar path) still passes.
- The testcontainers-go Kafka module starts, and a host producer and consumer exchange a message through the mapped advertised listener.

## Name filters match without the slash (2026-11-16)

**What failed:** testcontainers-go's `Reuse: true` created a second container under the same name and got `409 container name is already in use`. It looks the existing one up with the filter `name=^NAME$`, and DockAir matched only `/NAME`.

**Moby v26.1.0:** `filterByNameIDMatches` matches each name with and without its slash prefix (`daemon/list.go` line 200).

**Fix:** the container list matches name filters against both forms.

**Tests:** `anchoredNameFilterDockerClient` (Docker CLI: `^tc-reuse$`, `^/tc-reuse$` and `reuse$` each list only `tc-reuse`, not `tc-reuse-other`). With only `/NAME` matched, it fails.

**Native, Apple Container 1.7.1:** testcontainers-go's reuse test gets the same container ID back.

## Network labels with uppercase keys (2026-11-16)

**What failed:** testcontainers-go's `network.New` returned `LabelError(code: invalid_label_key_content, key: org.testcontainers.sessionId)`.

**Moby v26.1.0:** label keys are not validated beyond being map keys.

**Apple 1.7.1:** `ResourceLabels.validateLabelKey` accepts only lowercase Docker or OCI keys, and DockAir passed the request's labels to the native network.

**Fix:** Docker network labels already live in DockAir's network record, which inspect, list and label filters read. Nothing read them back from Apple. The native network now carries only `io.dockair.id`.

**Tests:** `networkLabelKeysDockerClient` (Docker CLI: create with `org.testcontainers.sessionId`, inspect and a label filter show it, and the native network has only the ownership label). The fixture runtime now rejects uppercase network label keys, as Apple does. With the request's labels passed through again, the test fails.

**Native, Apple Container 1.7.1:** testcontainers-go's network test creates its network, and two containers resolve each other by network alias.

## Exec that cannot start exits 126 (2026-11-16)

**What failed:** with long names fixed, testcontainers-go's reaper still died. Recorded `docker events` showed 193 `exec_die` events with exit code 125 in 11 seconds, then the reaper's `die`.
- testcontainers-go's listening-port wait runs `/bin/sh -c …` inside the container. Ryuk's image has no shell.
- The client treats 126 or 127 as "no shell, external check only" and retries on anything else.
- Its external check meanwhile connects to Ryuk and disconnects. Ryuk counts that as a client leaving and shuts down after its 10-second reconnection timeout.

**Moby v26.1.0:**
- `ContainerExecStart` sets exit code 126 whenever the process fails to start (`daemon/exec.go`).
- An attached `postContainerExecStart` writes the error and `\r\n` to stdout and returns success. A detached one returns the error.

**Fix:**
- A failure before the native started callback exits 126, with the diagnostic on stdout.
- A failure after it, or a cancelled start, keeps 125 on stderr.
- Detached starts still return the HTTP error.

**Tests:**
- `execStartFailureDockerClient` (Docker CLI: `docker exec` of a command that cannot start exits 126 with the error on stdout, and a later exec works). With 125 restored, it fails.
- The existing startup-failure tests now expect 126 and stdout.

**Native, Apple Container 1.7.1:** `docker exec` of `/bin/sh` in `testcontainers/ryuk:0.14.0` fails with Apple's `failed to find target executable`. testcontainers-go's reaper now passes its wait, and the generic suite passes with Ryuk enabled.

## Container names longer than 63 characters (2026-11-16)

**What failed:** every testcontainers-go 0.45 test failed before its own container: creating the reaper returned `400 name must be 1–63 letters…`. testcontainers-go names it `reaper_` plus the 64-character session ID (71 characters).

**Moby v26.1.0:** container names match `^/?[a-zA-Z0-9][a-zA-Z0-9_.-]+$` with no length limit.

**Apple 1.7.1:** a container ID is at most 63 characters (`ManagedContainer.nameValid`), and DockAir used the Docker name as the native ID.

**Fix:**
- Container create and rename check Moby's characters without a length limit. Network and volume names keep 63.
- A name longer than 63 gets the native ID `dockair-` plus 48 ID characters, which renamed containers already used when their old name was reused.

**Tests:** `containerNamesHaveNoLengthLimitButOtherNamesKeepSixtyThree`, and `longContainerNameDockerClient` (Docker CLI: a 71-character create, a 63-character name keeping its native ID, a rename to a longer name, and a 64-character volume name still refused). With the native-ID change reverted, the CLI test fails.

**Native, Apple Container 1.7.1:** the testcontainers-go reaper was created as `reaper_<session>` and started.

## Build-cache prunes return builder disk space to macOS (2026-11-16)

**What was observed:** after each cleanup pruned the builder back to the user's 321 cache records, its sparse `rootfs.ext4` still grew (4.6, 6.0, 7.4, 6.3 GB). BuildKit's own accounting was consistent: `buildctl du` reported 4.04 GB = 2.8 GB snapshots + 1.0 GB content. In one measurement the VM used 2.47 GB while the host file held 6.35 GB. A later manual `fstrim` brought it to 3.13 GB.

**Experiments:**
1. Trimming inside the REST prune handler right after `buildctl prune` (with and without `sync`) returned nothing on the host. A manual trim 0.3-10 s later did.
2. With delayed background trims, `docker builder prune` still returned nothing, and no trim ran. Docker CLI 29 makes `docker builder` an alias of `docker buildx`, which prunes through BuildKit's `Control/Prune` over `/grpc`, not `POST /build/prune`.
3. A temporary probe through DockAir's native exec showed the builder process with full capabilities (`CapEff 000001ffffffffff`) and `fstrim -v` trimming 803 MB, so the exec path itself works.

**Fix:**
- `scheduleBuilderTrim` runs `sync && /sbin/fstrim /` as root in the builder in the background, at 0, 2 and 10 seconds. It is called after a REST prune that deleted records, and after every `Control/Prune` the `/grpc` bridge forwards.
- Failures are logged, and the prune response does not change.

**Tests:**
- `buildCacheUsesTheRunningNativeBuilder`: a prune that deletes records runs the trim, and a failed trim still returns BuildKit's result. With `BuildCache.swift` stashed, it fails.
- `buildCachePruneThatDeletesNothingDoesNotTrim` (fresh fixture).

**Native, Apple Container 1.7.1:** a 734 MB cache-only build record pruned with `docker builder prune -f --filter id=…` returned 716,892 KiB and 716,872 KiB to the host within 3 seconds (two runs, no manual trims). A raw `POST /v1.45/build/prune` returned 716,892 KiB within 3 seconds.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **579 Swift tests** passing.

## `--hostname`, shared between containers (2026-11-16)

**What failed:** `--hostname` and Compose `hostname:` returned `501 custom container hostnames` (the nginx-nodejs-redis sample, in both sweeps).

**Moby v26.1.0:** the default hostname is the ID's first 12 characters (`daemon/container.go` lines 193-198). The server does not validate a set hostname, and several containers may share one.

**Apple 1.7.1:**
- The guest hostname is the first label of the first attachment's hostname, or of the container ID (`RuntimeService.swift` lines 1196-1198).
- Attachment hostnames must be unique across all containers, running or stopped (`AttachmentNameValidator`, `hostname(s) already exist`).
- Without an attachment, the guest uses the container ID.

**Fix:**
- `Hostname.swift` accepts a hostname of one DNS label (letters, digits and hyphens, 63 bytes at most).
- `NativeRuntime.create` rewrites the first attachment as `NAME.dockair-<12-character id prefix>.`, keeping its MAC address, MTU and aliases. The guest reports `NAME`, and the attachment name stays unique.
- DockAir's extra-hosts self record uses the hostname rather than the attachment's FQDN.
- Dotted hostnames (the guest would keep only the first label), `--domainname`, and a hostname with `--network none` return `501`.

**Tests:**
- `hostnamesAreSingleDNSLabelsCarriedUniquely`.
- `hostnameDockerClient` (Docker CLI): two containers share `web1`, inspect reports it, and the three refusals.
- `nativeSharedHostname` (new, native): a running `-h web1` container and a second `-h web1` container both report `web1`. The second resolves `web1` at once through Apple's hosts file, and a third with `--add-host` maps `web1` in DockAir's file. With the attachment name set to plain `web1.`, the second create fails with Apple's `hostname(s) already exist`.

**Observed:** an immediate self lookup in a container with `--add-host` missed once and succeeded after one second. That is the documented `--add-host` window: DockAir writes the self record after the process starts, because Apple reports the address no earlier. The test waits for it.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **578 Swift tests** passing.

## Image content is copied into new volumes (2026-11-15)

**What failed in the Compose sweep:** angular and react-express-mongodb mount `./src:/app` plus an anonymous `/app/node_modules` volume. Both started with an empty `node_modules` (`Could not find '@angular-devkit/build-angular'`, `nodemon: not found`), and create warned `Image content is not copied into new DockAir volumes.` nginx-golang-postgres (`user: postgres`) could not create `/var/lib/postgresql/18` in the image-declared volume's root-owned disk.

**Moby v26.1.0:** `populateVolumes` (`daemon/create_unix.go` lines 80-129) runs at create for volume mounts with `CopyData`, when the destination exists in the container's root filesystem. `copyExistingContents` (`container/container_unix.go` lines 389-404) copies only into an empty volume, with continuity's `fs.CopyDir`, which also applies the source directory's owner and mode to the volume root.

**Apple 1.7.1:** a created container's bundle points at its root filesystem image (the image snapshot until the first start). `EXT4.EXT4Reader` publicly offers `stat`, `listDirectory` and `readFile`. Its extended-attribute types keep their fields internal, so xattrs cannot be read through the public API.

**Fix:**
- `VolumeCopyUp.swift`: `ImageTree` walks a subtree with the reader. It collects owners, modes, atime and mtime (nanoseconds and the epoch extension), symlink targets (inline below 60 bytes, otherwise the first extent or direct block read from the device), and hardlinks by inode number. It rejects invalid entry names and skips sockets, FIFOs and devices.
- `populateLinuxVolume` formats a new disk with the tree, setting the root's owner and mode, and renames it over the empty one.
- `populateHostVolume` writes files, directories, symlinks and hardlinks with modes (setuid, setgid and sticky dropped) and modification times.
- `pristineVolumes` (a new snapshot field) marks volumes no container has mounted. After native creation, `createContainer` copies into those whose destination the image has as a directory, then clears them. A failure fails the create.
- Anonymous volumes now get 64 GiB sparse disks instead of 1 GiB. The create warning is gone.

**Tests:**
- `copyUpReadsAnImageSubtreeWithOwnersLinksAndHardlinks` and `copyUpPopulatesExt4VolumesWithOwnersAndHostVolumesWithModes`, on an image built with Apple's formatter: uid 999 / gid 998 / 0700 root, a 300,000-byte file, short and 82-byte symlinks, a hardlink pair, timestamps, no `lost+found`.
- `copyUpDockerClient` (Docker CLI) checks:
  - an anonymous ext4 volume (root uid 999, 64G options);
  - a named host volume filled once and not refilled after a file is removed;
  - a missing destination leaving a new volume empty.

  With the create integration stashed, it fails (the warning is printed, uid 0, no files).

**Native, Apple Container 1.7.1:**
- `postgres:17.6-alpine`'s `/var/lib/postgresql/data` reads `postgres 1777` both without a volume and on an anonymous one.
- A locally built image with `/app/node_modules` owned by `app`: with `-v src:/app -v /app/node_modules`, the container read its source, the module and a symlinked module, owned by `app`. A named volume received the files and symlink.
- `postgres:18-alpine --user postgres -v pg18data:/var/lib/postgresql` was ready after 2 s on an automatically chosen ext4 volume owned by `postgres`.
- `nativeVolumeCopyUp` (new: anonymous `/etc/apk` on alpine; named postgres data path keeps `postgres 1777`) passed. With the create integration stashed, it fails.
- Sweep rerun: angular and react-express-mongodb came up with every service running.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **575 Swift tests** passing.

## Container listing waits for pending creates (2026-11-15)

**What failed in the Compose sweep rerun:** nginx-nodejs-redis's `up` failed on `web2` (custom hostname). The immediate `down` removed no container and then failed with `network sw-nginx-nodejs-redis_default is in use`, leaving `redis-1` created. A second `down` removed everything.

**Mechanism:** a create holds the mutation gate for its whole native create, which takes seconds, while `GET /containers/json` is not a mutation. A record is stored only after the native create, so a listing during a create, or one queued behind it, misses that container. Docker's create is near-instant, so the window rarely shows there.

**Reproduction:** `docker create --name race-N --network racenet alpine:3.22 true &`, then `docker ps -a --filter name=race-N` 50 ms later, listed 0 containers in 4 of 4 runs. A 300 ms delay on `--network none` hid the window (1 of 1, three times).

**Fix:** `Gateway.handle` counts `POST /containers/create` in `pendingCreates` before waiting for the gate, so queued creates count too. `listContainers` waits, up to 30 seconds, until none are pending. Pulls and other mutations do not delay listings.

**Test:** `containerListingWaitsForPendingCreates` holds one fixture create, queues a second, and checks that a listing does not answer within 200 ms. After release, both creates return `201` and the listing names both. With the wait removed, it fails both checks.

**Native, Apple Container 1.7.1:** the 50 ms reproduction listed the container in 4 of 4 runs. A nginx-nodejs-redis rerun failed `up` as before, and its single `down` exited cleanly with no containers, extra networks or volumes left.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **571 Swift tests** passing.

## Labels whose values contain `=` (2026-11-15)

**What failed in the Compose sweep rerun:** Portainer's create failed with `invalidArgument: "invalid label format com.docker.desktop.extension.api.version=>= 0.2.2"`, a label inherited from its image. Moby merges image labels into a container's labels.

**Apple 1.7.1:** `Parser.labels` (`Sources/Services/ContainerAPIService/Client/Parser.swift` lines 311-328) splits each flag with `split(separator: "=", maxSplits: 2)`. A value containing `=` yields three parts and is refused, and an empty value is dropped (related: #2013). DockAir passed every label through that parser as a `key=value` flag.

**Fix:** `NativeRuntime.create` passes no label flags and sets `ContainerConfiguration.labels` to `nativeLabels(record)`: the Docker labels plus `io.dockair.id`, which overrides a client-supplied value as before.

**Tests:**
- `nativeLabelsKeepValuesWithEqualsAndOwnership`.
- `nativeLabelsWithEqualsReachApple` (new, native): `--label 'version=>= 0.2.2' --label 'cmd=docker run -e A=b' --label empty=` creates and runs, and Apple's configuration holds all three values and the ownership label. With the parser path restored, the create fails with `invalid label format cmd=docker run -e A=b`.

**Sweep rerun:** Portainer came up (`0.0.0.0:9000->9000/tcp`). It also uses the `/var/run/docker.sock` mapping.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **570 Swift tests** passing.

## A started container's service DNS name answers before start returns (2026-11-15)

**What failed in the Compose sweep:** the nginx proxies in nginx-golang, nginx-flask-mongo, nginx-golang-mysql and nginx-aspnet-mysql exited with `host not found in upstream "backend"`. Compose starts a dependent service right after its dependency's start returns. DockAir published records only through the one-second reconciliation loop and CoreDNS's `reload 2s 1s`.

**Reproduction:** with both containers created first, `docker start backend` followed at once by `docker start -a client` (`getent hosts api`) missed 3 of 6 times. A first harness that ran `docker run` for the client hit 5 of 5, because creating the client hid the window.

**Experiments:**
1. Waiting after start until the helper answers the name with the container's address, regenerating the Corefile once: 6 of 6 hits; starts 0.87-2.16 s against a 0.50-0.59 s baseline.
2. Adding one `SIGUSR1` to the helper: mostly 0.5 s, but one 2.1 s and one 5.5 s (timeout).
3. Regenerating on every poll and sending `SIGUSR1` on each change: 5 of 12 runs timed out. The helper's log showed both `SIGUSR1: loading updated Caddyfile: open /config/Corefile: no such file or directory` (the atomic replacement seen mid-rename through VirtioFS) and `Restart failed: getting old listener file: file tcp [::]:53: use of closed network connection` (a signal reload racing the reload plugin, leaving the old records).
4. Shipped: regenerate on every poll (Apple may report the attachment only after the process starts), with no signal. 12 of 12 hits; starts 0.51-2.57 s.

**Fix:**
- After `startContainer` persists the run, a container on a service-DNS network calls `publishServiceDNSRecords`. For each of its service-DNS networks, it regenerates the Corefile and polls the helper with an A query for the container's name until the answer includes its address, up to 5 s.
- It stops early if the container stops. A timeout or error is logged and does not fail a start whose process is already running.
- `dnsAnswerAddresses` parses A answers, including compressed names.

**Tests:**
- `dnsAnswerAddressesReadsCompressedARecords`: a skipped CNAME, two A records, and truncation.
- `nativeServiceDNSAnswersOnceStartReturns` (new): four create/create/start/`start -a` rounds, each requiring `hit`. It passed in 11.6 s. With the start-path change stashed, it fails with `miss`.

**Sweep rerun:** nginx-golang and nginx-golang-mysql came up with every service running. nginx-golang-mysql also needed the automatic ext4 database volume.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **568 Swift tests** passing.

## `docker load` uploads are spooled to disk (2026-11-15)

**What was limited:** the HTTP handler buffered every request body in memory. `/images/load` was capped at 512 MiB (`request body exceeds 536870912 bytes`), and classic archives counted their decoded layers against the same 512 MiB.

**Fix:**
- For `POST /images/load`, `HTTPHandler` writes body chunks to a private `upload-<id>` file in the state directory, up to 32 GiB.
- At the end of the request, it maps the file (`.alwaysMapped`) and unlinks it at once, so the mapping keeps the bytes until the request is done.
- A failed request or a dropped connection removes the file.
- The classic-archive layer budget uses the same 32 GiB. Other bodies keep their limits.

**Test:** `imageLoadUploadsAreSpooledPastTheRequestBuffer` streams a 520 MiB body to `/images/load?bogus=1`. The handler answers `501 image load option bogus` rather than the request buffer's `413`. A second upload aborted halfway leaves no `upload-*` file. With `HTTP.swift` stashed, the first expectation fails.

**Native, Apple Container 1.7.1:** `docker save` of the 738 MB `dockair-big:1` wrote 704 MB. After `docker rmi`, `docker load -i` printed `Loaded image: docker.io/library/dockair-big:1`, and the image ran with its 734,003,200-byte file. DockAir's peak `phys_footprint` during the load was **13.0 MiB**, and no spool file remained.

**Final `make check`:** **166 Node tests**, **15 Bun tests** and `swift format lint --strict` passed, but the Swift suite failed `subprocessOutputArrivesBeforeProcessExit` on its 1-second deadline under parallel load. The rerun passed all **566 Swift tests**. That test is deflaked separately.

## Buildx image exports are spooled to disk (2026-11-15)

**What failed in the Compose sweep:** the react-express-mysql and react-java-mysql frontend builds failed with `ResourceExhausted … BuildKit image archive exceeds 512 MiB`. The Docker-driver export was appended to one in-memory `Data`. `extractBuild` then copied each tar entry with `subdata` before writing it, so a large layer was held twice.

**Fix:**
- The `FileSend` export is written to a private `export.tar` in an `ArchiveWorkspace` under the state directory, up to `maxImageArchiveBytes` (32 GiB), and mapped back with `Data(contentsOf:options: .alwaysMapped)`.
- `extractBuild` writes regular entries from a range of its input instead of a copy.
- Image-load preparation and packed-size checks use the 32 GiB limit. The HTTP upload bound for `docker load` (512 MiB) is unchanged.

**Tests:** `dockerBuildKitImportAcknowledgesCompletionAndErrors` (four modes) now also checks that, while the native load is pending, exactly one spooled `export.tar` holds the transferred bytes, and that every workspace is removed afterwards. All 127 build, archive and image-load tests pass.

**Native, Apple Container 1.7.1, Buildx 0.39.0:**
- react-express-mysql's frontend now builds and loads (`sending tarball 9.4s done`). Its container then exits with `react-scripts: not found`, because its anonymous `/code/node_modules` volume does not receive the image's files: copy-up is not implemented.
- A synthetic 738 MB image (`RUN head -c 734003200 /dev/urandom > /big`) built in 21 s. DockAir's peak RSS was 730 MiB of clean mapped file pages, and its peak `phys_footprint` over 41 samples was **14.0 MiB**.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **565 Swift tests** passing.

## Automatic ext4 for database volumes; one running container per ext4 disk (2026-11-15)

**What failed in the Compose sweep:** seven projects with `db_data:`-style named volumes crash-looped their database. MariaDB and mongo logged `chown: changing ownership of '/var/lib/mysql/': Operation not permitted`, and PostgreSQL failed the same way.

**Why shared directories cannot serve databases.** Probing an Apple VirtioFS share from Apple Container 1.7.1's guest (kernel 6.18.56):
- Inside the share, files show as `0:0`, `chown 999:999` returns 0 without effect, `chmod` works, and `nobody` can create files and directories.
- On the share's root, `chown` and `chmod` fail with `Operation not permitted`.

Database entrypoints `chown` their data root, and PostgreSQL refuses a data directory it does not own.

**Why volumes cannot be shared like Docker Desktop, OrbStack, Colima or kiri.** Those engines run every container in one Linux VM; kiri, for example, keeps volumes as directories on one ext4 data disk. Apple Container runs one VM per container:
- The guest kernel config has `CONFIG_9P_FS=y` with only `CONFIG_NET_9P_VIRTIO`, `CONFIG_FUSE_FS=y`, and no NFS client.
- Containers lack `CAP_SYS_ADMIN` (`CapEff 00000000a80425fb`).
- Apple's `Filesystem.FSType` offers only `block`, `volume`, `virtiofs` and `tmpfs`.

No Linux filesystem can therefore be served to several VMs. Upstream requests: apple/container #1413, #1911, #889.

**Fix:**
- `createVolume` without options records the volume in `undecidedVolumes`, a new snapshot field that older state files decode as empty.
- At the volume's first mount, `resolveMounts` checks the target against the image's `Config.Volumes`. At or under such a path, while still empty and unreferenced, the volume becomes a 64 GiB sparse ext4 disk, and `Options` records `{"type":"ext4","size":"64G"}`. Otherwise it stays a host directory.
- Compose compares only a volume's config-hash label (`reconcile.go`, `observed.ConfigHash`), never `Options`.
- `type=directory` opts out.
- The one-reference rule became one running container: `resolveMounts` accepts other containers' references, and `startContainer` (API start, restart and restart policies, all under the mutation gate) refuses a start while another container using the disk is not stopped.
- Formatting cost: 1 GiB, 16 GiB and 64 GiB disks took about 0.01 s and 10-15 MB.

**Tests:**
- `undecidedVolumesBecomeExt4UnderImageDeclaredPaths`: conversion under a declared parent (postgres 18's `/var/lib/postgresql`), persisted options and mountpoint, a directory kept for a first non-declared mount, the `type=directory` opt-out, a volume created implicitly by its first mount, and a non-empty directory left alone.
- `stateWithoutUndecidedVolumesDecodes`.
- `automaticVolumesDockerClient` (Docker CLI) checks:
  - `Options` change from `{}` to ext4 at first create;
  - a second container created for the same disk;
  - its start refused while the first runs, then allowed after the first stops.
- `linuxVolumeRejectsReplacedBackingAndConcurrentlyRunningContainers`: two concurrent creates both succeed, and of two concurrent starts exactly one runs.
- With conversion and the start check disabled, these tests fail 11 expectations.

**Native, Apple Container 1.7.1:**
- `nativeAutomaticDatabaseVolume` (new) ran `postgres:17.6-alpine` on a volume created without options. Inspect reported ext4, `pg_isready` succeeded, and the data directory is `postgres:700`. With conversion disabled, it fails with `chown: /var/lib/postgresql/data: Operation not permitted`.
- `nativeDockerLinuxVolumes` (updated): a second container's start is refused while the first runs; after the first stops, the second reads the data.
- Sweep rerun:
  - MariaDB is healthy in nginx-golang-mysql, nginx-flask-mysql and nginx-aspnet-mysql.
  - gitea-postgres and spring-postgres now fail inside PostgreSQL 18's entrypoint (`in 18+ … there appears to be PostgreSQL data in /var/lib/postgresql/data (unused mount/volume)`). That is the image's own layout check for these samples' pre-18 mount path.
  - nginx-golang-postgres runs as `user: postgres` and cannot create `/var/lib/postgresql/18` in the image-declared volume's root-owned disk. Docker copies the image directory's ownership into a new volume, which DockAir does not do yet.
  - The remaining nginx failures are the service-DNS start race (`host not found in upstream`).

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **565 Swift tests** passing.

## `/var/run/docker.sock` binds reach the gateway (2026-11-15)

**What failed in the Compose sweep:** portainer and traefik-golang bind `/var/run/docker.sock`, which does not exist on a Mac without Docker Desktop. Both failed with `bind source must be an existing absolute host path`. With the missing-source change, they would instead try to create a directory there.

**Background:** Docker Desktop maps that path to its engine. DockAir already forwards existing Unix-socket binds through Apple's socket forwarding. The Testcontainers Ryuk scenario binds the gateway's own socket that way.

**Fix:**
- `GatewayServer.start` records the socket it serves.
- `resolveMounts` substitutes that socket for a bind source of `/var/run/docker.sock` (compared lexically normalized) when nothing exists at that path on the host.
- An existing path is used as it is, which may be another engine.

**Tests:**
- `dockerSocketBindsReachTheGatewayOnlyWithoutAHostEngine`, with the host path injected: the substitution applies to the exact and a non-normalized path, creates nothing, leaves an existing host socket alone, and leaves other binds alone.
- `dockerSocketBindDockerClient` (Docker CLI; runs only where `/var/run/docker.sock` is absent): `create -v /var/run/docker.sock:/var/run/docker.sock` stores the gateway's socket as the source.
- With the substitution disabled, both fail.

**Native, Apple Container 1.7.1, no `/var/run/docker.sock` on the host:** `docker run --rm -v /var/run/docker.sock:/var/run/docker.sock python:3.12-alpine` queried `/_ping` and `/version` over the socket from inside the guest, and got `200 OK` with `Server: DockAir/0.21.0`.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **561 Swift tests** passing.

## Missing `-v` bind sources are created (2026-11-15)

**What failed in the Compose sweep:** the minecraft sample binds `~/minecraft_data:/data` and failed with `bind source must be an existing absolute host path`.

**Moby v26.1.0:**
- `ParseMountRaw` (the `-v`/`Binds` form) parses without the existence check (`volume/mounts/linux_parser.go` line 281). `MountPoint.Setup` then creates the source with `MkdirAllAndChownNew(…, 0o755, …)` and ignores `ENOTDIR` for an existing file (`volume/mounts/mounts.go` lines 205-227).
- `ParseMountSpec` (the `Mounts` form) requires an existing source unless `BindOptions.CreateMountpoint` is set (`linux_parser.go` lines 83-93). The error is `invalid mount config for type "bind": bind source path does not exist: <path>` (`validate.go` and `errors.go`), and `Setup` is skipped unless `CreateMountpoint` is set (`daemon/volumes.go` lines 224-227).

**Fix:**
- `resolveMounts` marks absolute `Binds` sources as creatable and accepts `BindOptions` holding only `CreateMountpoint`.
- Missing creatable sources are created with mode 0755 only after every mount in the request has been validated, so a rejected create leaves nothing on the host. Moby creates them at start, which a failed create never reaches.
- Other `Mounts` binds keep Moby's error text, and other bind options still return `501`.

**Tests:**
- `bindSourcesAreCreatedOnlyWhenMobyWould`: `CreateMountpoint` creates a 0755 directory and resolves its path; a plain `Mounts` bind fails without creating anything; `Propagation` is refused.
- `bindSourceCreationDockerClient` (Docker CLI) checks:
  - `create -v <missing>:/data` creates the directory and stores the resolved source;
  - `--mount type=bind,src=<missing>` returns Moby's message;
  - a create with duplicate destinations creates neither source.
- With `Volumes.swift` stashed, both fail (`does not support mount option BindOptions`, `made.code == 0`, Moby's message missing).

**Native, Apple Container 1.7.1:** `docker run --rm -v <missing>/app:/data alpine:3.22 sh -c 'echo from-guest > /data/f'` through a scratch gateway created the host directory (`drwxr-xr-x`), and the host read `from-guest` from the file.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **559 Swift tests** passing.

## Pull and create default to the Mac's platform (2026-11-15)

**What failed in the Compose sweep:**
- `mongo` (nginx-flask-mongo) downloaded 55 blobs and more than 6.5 GB before the 15-minute timeout. The stored image held six variants: linux/amd64, linux/arm64, two Windows images of 3.4 GB each, and two attestations.
- `redislabs/redismod` (flask-redis, nginx-nodejs-redis), a single amd64 manifest, pulled and then failed with `No such image platform:`.

**Moby v26.1.0:**
- A pull without a platform keeps only manifest-list entries matching the host's `linux/arm64/v8` (`filterManifests` in `distribution/pull_v2_unix.go` lines 21-48). With none, it fails with `no matching manifest for linux/arm64/v8 in the manifest list entries` (`pull_v2.go` lines 933-940). A single manifest is pulled whatever its architecture (line 692).
- Create without a platform uses the stored image and warns when it does not match the host (`daemon/create.go` lines 84-101).

**Apple 1.7.1:**
- `ImageStore.pull` with no platform matches every entry (`createPlatformMatcher`, `Platform.swift` lines 325-334). The CLI's default is the same (`DefaultPlatform.resolve` returns nil).
- `ClientImage.platforms` lists runnable platforms, without attestations, from the local index or the registry, without layers (`ClientImage.swift` lines 294-324).
- A single manifest whose platform does not match a requested one is refused (`ImageStore+Import.swift` lines 89-91).

**Fix:**
- `pullImage` without `--platform` asks for the runnable platforms and pulls linux/arm64, else linux/amd64 (Rosetta). Anything else returns Moby's error. An index whose only Linux entry is amd64 is pulled, which Moby would refuse.
- `imageVariant` without a platform prefers linux/arm64, then linux/amd64. This covers create, inspect, history, listing and prune labels.
- A create that falls back records `linux/amd64` as the container's platform, which enables Rosetta, and returns Moby's warning text.

**Tests:**
- `defaultPullPlatformPrefersTheHostThenRosetta` and `imageVariantFallsBackToAmd64OnlyWithoutARequestedPlatform`.
- `imagePlatformsDockerClient` (Docker CLI) checks:
  - the pulled platform for arm64+amd64+Windows, amd64-only and explicit `--platform`;
  - Moby's error for s390x only;
  - `Architecture` in inspect for an amd64-only image;
  - create's warning and recorded platform;
  - no warning for arm64.
- `imageHistoryHandlesAbsentHistoryAndTimestamps` now expects the amd64 fallback, and still expects an error for an s390x-only image.
- With pulls back on Apple's default and the variant choice back to arm64 only, the two new behavior tests fail 10 expectations.

**Native, Apple Container 1.7.1, scratch gateway:**
- `docker pull hello-world` stored only linux/arm64; its index also lists Windows images.
- `docker pull amd64/alpine:3.22`, then `docker run --rm amd64/alpine:3.22 uname -m`, printed Moby's warning and `x86_64`.
- `docker pull s390x/alpine:3.22` returned `no matching manifest for linux/arm64/v8 in the manifest list entries`.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **557 Swift tests** passing.

## Buildx starts a stopped builder on demand (2026-11-15)

**What failed:** in the Compose sweep (docker/awesome-compose at 30f4b7f), every `build:` service failed with `does not support privileged containers` while Apple's builder was stopped. `/grpc` returned `503 native BuildKit builder is not running`. Buildx 0.39.0 picks the default driver by a `/grpc` dial (`driver/docker/factory.go` lines 29-41); when it fails, `docker-container` (always supported, `driver/docker-container/factory.go` lines 34-39) wins, and it creates a privileged `moby/buildkit` container. The 503's advice never reached the user. Classic `/build` was unaffected, because `container build` starts the builder itself.

**Apple 1.7.1:** `Builder.start` (`Sources/ContainerBuild/Builder+Start.swift` lines 94-153) deletes and recreates an existing builder, and its cache, when its image, CPUs, memory, managed environment, DNS or SSH mode differ from the request. It also deletes the builder when a start fails (lines 310-312). So calling `container builder start` for an existing builder could discard the cache.

**Fix:** `BuildKitStarter` runs before `/grpc` and `/session` when `buildctl debug info` fails:
- A stopped builder is started with the ordinary runtime start, without reconciling or deleting anything.
- `container builder start` runs only when no builder exists.
- A stopped builder with SSH forwarding, or one that is stopping, returns `503`.
- Concurrent requests share one start, and readiness is awaited for up to 60 seconds.

**Tests:**
- `buildKitStarterStartsAStoppedBuilderAsItIs`, `buildKitStarterCreatesAMissingBuilderOnceForConcurrentCallers` (four callers, one create), `buildKitStarterRefusesBuildersItCannotStartSafely` (SSH, stopping, a readiness timeout).
- `dockerBuildKitUpgradeStartsAStoppedBuilder`: `POST /grpc` answers `101` and starts the builder once.
- `buildxSelectsTheDockerDriverWhileTheBuilderIsStopped` (Docker CLI and Homebrew Buildx 0.39.0): `docker buildx inspect` reports `Driver: docker`.
- With `/grpc` reverted to the check-only path, both endpoint tests fail (`Driver: docker` missing, start count 0).

**Native, Apple Container 1.7.1, builder stopped:** `docker buildx build --load` through a scratch gateway with a fresh Docker config took 3.5 s including the builder start, and the image ran. `docker buildx inspect` reported `Driver: docker`, `Status: running`. The builder kept its creation date (2026-11-08), so it was started, not recreated, and all 321 pre-existing cache records remained.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **554 Swift tests** passing. One earlier full run failed `subprocessOutputArrivesBeforeProcessExit` on its 1-second deadline under parallel load; it passed alone three times (4 ms each) and in the next two full runs.

## `--add-host` and `host-gateway` (2026-11-15)

**What failed:** the flag sweep found `--add-host` rejected (`does not support option ExtraHosts`), including Compose's common `extra_hosts: ["host.docker.internal:host-gateway"]`.

**Moby v26.1.0:**
- `ValidateExtraHost` cuts at the first colon and accepts an IP address or `host-gateway` (`opts/hosts.go` lines 180-193).
- The hosts file has the IPv4 and IPv6 defaults (`libnetwork/etchosts/etchosts.go` lines 28-37), then the extra hosts (`buildHostsFile`), then the self record `<IP> <FQDN> <first label>` added when the endpoint joins (`updateHostsFile`, `libnetwork/sandbox_dns_unix.go` lines 136-160). Each record is `IP<TAB>names`.

**Apple 1.7.1:**
- `RuntimeService` writes its own `/etc/hosts` (localhost and the self record) into the guest root filesystem during bootstrap, with a comment that user entries are not supported yet (lines 278-289).
- The attachment, and with it the address, is allocated in bootstrap (line 193). It is reported only once the container is running: the sandbox's `state` lists attachments only in `.running` (lines 493-501), and `ContainersService.startProcess` copies them into the snapshot after the init process starts (lines 529-531).
- Attachment options are only `mac`, `mtu` and `alias`, with no static address.
- Apple's network DNS does not resolve the container's own hostname (`nslookup $(hostname)` returned `NXDOMAIN`), so the self record cannot be left out.

**Design, and what was tried first:** a `beforeProcess` hook between bootstrap and process start, reading the attachment from the service snapshot and then from the sandbox's `RuntimeClient.state()`, received no attachments in either case. It was removed.

The shipped design:
- `HostsFile.swift` validates `ExtraHosts` at create and writes a gateway-owned file mounted read-only at `/etc/hosts`. Names with whitespace or `#` are also refused, because they would change the file's structure.
- Before native creation and before every start, the file is written without the self record, with `host-gateway` set to the primary network's gateway.
- Right after the process starts, `startContainer` reads the attachment and rewrites the file with the self record. A failure there is logged rather than failing a start whose process is already running.
- Writes reuse `writeResolverFile`: in place, at one length that depends only on the extra hosts (rounded to 512 bytes, padded with comment lines shorter than 64 bytes).
- Containers without extra hosts keep Apple's file. Mounts or tmpfs over `/etc` or `/etc/hosts` cannot be combined with extra hosts. The file is removed with the container.

**Tests:**
- `hostsContentsFollowMobysLayoutAndKeepOneLength` checks the record order and format, IPv6 entries, `host-gateway`, the FQDN and first-label self record, an equal length before and after start, and line widths.
- `extraHostsValidationFollowsMoby` checks the accepted forms (IPv4, IPv6, `host-gateway`), Moby's two messages, the structural refusals, and `host-gateway` with `--network none`.
- `extraHostsDockerClient` (Docker CLI) checks:
  - the file path, mode `0644` and create-time content without a self record;
  - inspect's `ExtraHosts`;
  - after start, the gateway and self records at an unchanged size;
  - removal with the container, and no file without extra hosts;
  - the three create errors.

**Native, Apple Container 1.7.1, cached `alpine:3.22`, default network:**
- `nativeExtraHosts` passed (2.7 s, then three more runs). As `nobody` in the guest, `getent` resolves `db.internal` to `10.1.2.3`, `host.docker.internal` to the default route's gateway, and the container's hostname to its `eth0` address. Writing `/etc/hosts` fails. After `docker restart`, the self record matches the new `eth0` address.
- With the source changes stashed, it fails with `does not support option ExtraHosts`.
- By hand, through a scratch gateway: five `docker run --rm` shells resolving their own hostname as their very first command all found it (`immediate:hit`), and six immediate `exec` lookups of an extra host and the self record all succeeded.
- **Unexplained:** under the removed hook design, the first native run found `getent hosts db.internal` empty although the create-time file held it. It did not recur under the shipped design, and the cause was not established.

**Regression, `make test-phase2` (VPN off):**
- The first run passed all 14 native cases, but the postflight reported `containers +0 -0 ~1`. A container left running by the manual check (`sleep 300`) under the stopped scratch gateway had exited during the run.
- After deleting it, the rerun passed 14 native cases and both profile checks, with the inventory unchanged (1 container, 1 network, 0 volumes, 30 images).

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **549 Swift tests** passing.

## json-file log configuration (2026-11-15)

**What failed:** the flag sweep found `--log-driver json-file` and `--log-opt max-size=10m` rejected (`does not support option Type` / `Config`), although json-file is Docker's default. Compose `logging:` blocks send both.

**Moby v26.1.0:** json-file accepts `max-file`, `max-size`, `compress`, `labels`, `labels-regex`, `env`, `env-regex` and `tag`, and anything else is `unknown log opt '<key>' for json-file log driver` (`daemon/logger/jsonfilelog/jsonfilelog.go` lines 155-171). Without options it never rotates, like Apple's `stdio.log`.

**Fix:** `LogConfig.swift` accepts an empty type or `json-file` with those keys. Options add a create warning (`DockAir keeps container output in one unrotated log; log options … are not applied.`), which the Docker CLI prints as `WARNING:`. Unknown keys return Moby's `400`, and other drivers return `501 logging driver X`. Inspect reports `{"Type":"json-file","Config":{}}` when no type was given, as Moby fills in its default.

**Test:** `logConfigDockerClient` (Docker CLI) covers a plain create and `--log-driver json-file`, both reporting `{"Type":"json-file","Config":{}}` with no warning; `max-size`/`max-file`, with the warning and the options kept in inspect; and `local`, `none` and `--log-opt mode=…` rejected with the expected messages. It fails 9 expectations with the source changes stashed.

**Real runtime, Apple Container 1.7.1:** `docker run --log-driver json-file --log-opt max-size=1m --log-opt max-file=2 alpine:3.22 echo hello-logs` through a scratch gateway printed the warning and `hello-logs`; `docker logs` returned `hello-logs`, and inspect showed the options.

## `--mount type=tmpfs` (2026-11-15)

**What failed:** the flag sweep found `--mount type=tmpfs,target=/x` rejected (`does not support mount type tmpfs`, or `mount option TmpfsOptions` with a size), although `--tmpfs /x` worked. Compose's long volume syntax for tmpfs sends the former.

**Moby v26.1.0:** a tmpfs mount must not have `Source` or `BindOptions` (`volume/mounts/linux_parser.go` lines 113-122). `ConvertTmpfsOptions` (lines 368-409) emits `ro` for a read-only mount, `mode=%o`, and `size=` with the largest of `g`, `m` and `k` that divides the byte count, or no suffix. API 1.45 has only `SizeBytes` and `Mode`.

**Fix:** `TmpfsMounts.swift` collects `HostConfig.Tmpfs` and tmpfs `Mounts` into Apple's `tmpFs` flags (`DESTINATION[:OPTIONS]`, passed through to the guest mount by `Parser.tmpfsMounts`). `resolveMounts` validates tmpfs entries without creating a host mount. `--tmpfs` destinations now join the duplicate-destination check, and implicit anonymous volumes skip tmpfs destinations. The managed-resolver guard and the stopped-archive blocked paths use every tmpfs target.

**Tests:**
- `tmpfsMountOptionsFollowMobysConversion` covers the conversions (`ro,mode=1777,size=64m`, `2g`, `3k`, `1536`, `mode=700`), the rejected fields, negative sizes, out-of-range modes, unknown options and the combined flag list.
- `tmpfsMountDockerClient` (Docker CLI) creates with `--mount type=tmpfs,target=/scratch,tmpfs-size=64m,tmpfs-mode=1770 --tmpfs /run`, expecting `/run` and `/scratch:mode=1770,size=64m`, no host mount, and `/scratch` blocked for stopped archives. It expects duplicate-destination errors for tmpfs plus tmpfs, `--tmpfs` plus bind, and `/x` with `/x/`.

**Native, Apple Container 1.7.1:** `nativeTmpfsMountOptions` passed (1.1 s). `/proc/mounts` shows `tmpfs /scratch tmpfs` with `size=8192k`, the mode is `1777`, and `df` reports 8192 KiB. With the source changes stashed, the same run fails with `does not support mount option TmpfsOptions`.

## Stop signal and stop timeout (2026-11-15)

**What failed:** the `docker create` flag sweep found `--stop-signal` and `--stop-timeout` rejected (`does not support option StopSignal/StopTimeout`). Compose sends both for `stop_signal:` and `stop_grace_period:`, so such services could not be created.

**Moby v26.1.0:** `validateContainerConfig` parses `StopSignal` with `signal.ParseSignal` at create (`daemon/container.go` line 252; `invalid signal: X`). Commit's `merge` copies the image's `StopSignal` when the user set none (`daemon/commit.go` lines 116-117). `containerStop` uses the request's signal and timeout, else the container's, else SIGTERM and 10 seconds; a negative timeout waits forever (`daemon/stop.go` lines 57-106, `container.StopSignal`/`StopTimeout`).

**Apple 1.7.1:** `Utility.containerConfigFromFlags` already copies the image's `STOPSIGNAL` into `ContainerConfiguration.stopSignal` (line 265), and `ContainersService.stop` sends it when a request names no signal (lines 607-608). Its `Signal` parser accepts any case, an optional `SIG` prefix or a known number (containerization `Signal.swift` lines 36-50).

**Fix:** create accepts `StopSignal` (validated with Apple's parser, `400 invalid signal: X`) and `StopTimeout` (0–3600, the `t` query's bounds; other values `501`). A non-empty `StopSignal` replaces Apple's copied image signal. Stop and restart without `t` use `StopTimeout`, else 10 seconds (`stopTimeout` in StopSettings.swift). Inspect reports the native stop signal as `Config.StopSignal` when the user set none, as Moby's merge does. Commit already merged `StopSignal` from the container config.

**Tests:**
- `stopSignalAndTimeoutDockerClient` (Docker CLI): inspect shows `SIGINT 5`; stop without `-t` waits 5 s, `-t 2` overrides it, and restart uses 5; a container without the flags reports the image's `SIGQUIT` and stops with 10 s; `--stop-signal SIGFOO` and `--stop-timeout -1` fail with the expected messages.
- `stopSettingsFollowMobyAndApplesSignalSpellings`: `SIGTERM`, `term`, `sigusr1`, `15` and `RTMIN+1` are accepted; `0`, `SIGFOO` and `999` return `400`; timeouts 0 and 3600 are accepted, -1 and 3601 return `501`, and a string returns `400`.
- Both fail with the source changes stashed.

**Native, Apple Container 1.7.1, cached `alpine:3.22`, `--network none`:** `nativeStopSignalAndTimeout` passed (2.8 s). A PID 1 shell trapping INT and TERM received SIGINT on `docker stop` (`got-INT`, exit code 0). A shell ignoring SIGTERM with `--stop-timeout 1` stopped well within 7 s, rather than after the 10 s default.

## Responses carry the `OSType` header (2026-11-15)

**What failed:** a `docker create` sweep of common `docker run` flags against a scratch gateway on Apple Container 1.7.1 found that `docker create --device /dev/fuse alpine:3.22 true` failed inside the Docker CLI with `docker: unknown server OS:`, before any request reached DockAir. The `/_ping` response had `API-Version`, `Builder-Version`, `Docker-Experimental` and `Server`, but no `OSType`.

**Cause:** Moby v26.1.0's version middleware sets `OSType` to the daemon OS on every response (`api/server/middleware/version.go` line 71), and the CLI reads it from the ping to parse device options.

**Fix:** `HTTP.swift` adds `OSType: linux` next to `API-Version`. `--device` now reaches the gateway, which rejects it explicitly as before.

**Test:** `unixHTTPNegotiatesWithDocker` now runs `docker create --device /dev/fuse` and expects a daemon error and no `unknown server OS`. It fails without the header (both expectations) and passes with it.

## `docker build` with several tags loads one manifest per native call (2026-11-15)

**What failed:** `docker build -t dockair-mt:a -t dockair-mt:b` (BuildKit, Docker driver) `FROM alpine:3.22` on a cached base failed at `exporting to docker image format` with `NSCocoaErrorDomain Code=516 ... couldn't be copied ... because an item with the same name already exists`, naming the stored alpine layer. The same build with one tag succeeded. Apple's own `container build -t a -t b` succeeded, and the classic `POST /build` path runs that CLI, so only the BuildKit session import was affected.

**Cause:** the builder runs BuildKit v0.34.1 (`buildkitd --version`). Its OCI/Docker exporter calls `archiveexporter.WithManifest(*desc, names...)` (`exporter/oci/export.go` line 214), and containerd v2.4.1's `WithManifest` (`core/images/archive/exporter.go` lines 115-128) appends one index descriptor per name, each with `io.containerd.image.name` and `org.opencontainers.image.ref.name`. That is the same shape as a Docker 25 multi-tag save, so one native load hit the Apple ingest defect recorded below.

**Fix:** `prepareImageLoad` now splits any multi-descriptor index, not only for `docker load`. The BuildKit session's import calls the new `loadImageExport` (ImageLoad.swift), which loads either the single archive or each split layout through `loadOneImagePerCall` under one five-minute deadline, and returns every stored name. The build emits one `image` `build` event per name and returns the first name's descriptor to BuildKit.

**Unit tests:**
- `buildImageExportWithSeveralTagsLoadsOneNativeImagePerManifest` expects `load, tag split:2, load`, three names and no staging left.
- `buildImageExportRemovesWhatItCreatedWhenALaterLoadFails` expects rollback newest first.
- `dockerBuildKitImportAcknowledgesCompletionAndErrors` now drives the import through `loadImageExport`.

**Native, Apple Container 1.7.1, builder 0.13.3, cached `alpine:3.22`:**
- `nativeDockerBuildWithSeveralTags` builds with two tags through the Docker CLI and Buildx, checks that both tags have the same image ID, and runs `cat /proof` from the second tag. It passed (4.2 s).
- With the source changes stashed, it failed with the `516` error, so it catches the defect.
- `nativeBuildKitSessions` and the three `nativeDockerLoad*` tests still pass. The reproduction images were deleted.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **538 Swift tests** passing.

## Several descriptors in an OCI `docker load` load one manifest per native call (2026-11-15)

**What failed:** reproduced first with Apple's own CLI on 1.7.1, with no DockAir in the path. After `container image tag alpine:3.22` to two names and `container image save` of both, the archive's `index.json` held two descriptors with the same digest (`sha256:bfe7ceb9...`, one per name). `container image load` of it failed with `NSCocoaErrorDomain Code=516 ... couldn't be copied ... because an item with the same name already exists` (`NSPOSIXErrorDomain 17`). That is the same defect the classic path works around, and it held for every OCI archive whose descriptors reach stored blobs. Moby v26.1.0 `image/tarexport/save.go` (lines 199-284) writes one descriptor per tag in the same way, so a Docker 25+ `docker save` of several tags hits it too.

**Fix:** `splitImageLayout` (ImageLoad.swift) runs for `docker load` when `index.json` has more than one descriptor:
- Descriptors are grouped by manifest digest.
- Each group gets a layout holding its first descriptor unchanged, plus hard links to the blobs it reaches through image indexes and manifests.
- The other names in each group are applied by tag.
- Names follow Apple's `getImageReferencefromDescriptor` order (containerization 0.54.0 `LocalOCILayoutClient.swift` lines 196-221).

The sequential load, tag and rollback loop moved out of `LegacyLoadPlan` into the shared `loadOneImagePerCall` (ImageLayout.swift), unchanged. A single-descriptor index and BuildKit's export go through the old single load.

**Unit tests:** in `ImageLoadSplitTests`:
- `imageLoadSplitsAnOCIIndexIntoOneNativeLoadPerManifest` runs through the Docker CLI with five descriptors:
  - two images sharing a layer;
  - the first image under two names, once unnamed, and once repeated;
  - a blob no descriptor reaches, and a missing layer.

  It expects `load, tag split:2, load`, the original first descriptors alone in each index, exactly the reachable blobs in each layout, three `Loaded image` lines, and staging removed afterwards.
- `imageLoadSplitRemovesWhatItCreatedWhenALaterLoadFails` checks rollback newest first, with no `Loaded image` line.
- `imageLoadSplitRejectsAnIndexWithAnInvalidDigestBeforeNativeImport` covers traversal, `sha512` and uppercase hex, all `400` with no native call.
- `nativeLayoutNameFollowsApplesAnnotationOrder` checks the name precedence.

**Native, Apple Container 1.7.1, cached `alpine:3.22`, nothing pulled, containers `--network none`:**
- `make test-native FILTER=nativeDockerLoadOCIArchiveWithSeveralTagsOfStoredImages` passed (3.8 s). The test:
  - tags alpine twice;
  - loads a second image that differs from alpine only in `Env` and shares its layers;
  - `docker save`s all three (it asserts 3 descriptors with 2 distinct digests);
  - `docker load`s the archive while every name is still stored;
  - runs a container from the second tag and from the variant (`3.22`, `b`).
- The same test with the source changes stashed failed with the `516` error, so it catches the defect.
- Both classic native tests (`nativeDockerLoadClassic*`) still pass after the refactor. No test images or containers were left behind, and the two tags made for the CLI reproduction were deleted.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **535 Swift tests** passing.

**Not verified:**
- A real Docker Engine 25+ archive (none on this host); the descriptor layout was read from Moby's source instead.
- Multi-platform indexes (only the reachability walk is fixture-tested).
- Whether `docker build -t a -t b` through BuildKit's export hits the same defect.

## Service DNS readiness no longer raises SIGPIPE (2026-11-15)

**What failed:** Phase 2 case `nativeServiceDNSAndCompose` died twice with no assertion and an empty xunit report, leaving a `dockair-dns-*` helper and its network behind. The test process was killed by SIGPIPE (signal 13). With SIGPIPE ignored for diagnosis, the case instead failed with `service DNS helper did not become ready`.

**Cause:** while a corporate VPN that blocks local-network access was connected, every host-to-guest `send()` on the test host returned `EPIPE`, for both UDP and ICMP, on `default` and on user networks. Guest-to-host traffic worked, and bridges and routes were correct. The readiness probe's UDP `send()` therefore raised SIGPIPE: XNU's `sendit` (`bsd/kern/uipc_syscalls.c`) signals on `EPIPE` unless the socket has `SO_NOSIGPIPE` or the call passes `MSG_NOSIGNAL`. The DockAir daemon ignores SIGPIPE (`DockAir.swift`), but test processes running the gateway do not, so they died before cleanup.

**Fix:** the probe sets `SO_NOSIGPIPE`, following `Console.swift`'s `F_SETNOSIGPIPE`. `checkDNSResolver` now throws for socket, connect and send failures, and still returns `false` for receive timeouts and errors while the helper starts. If the last attempt could not send, the 502 names the helper address and `strerror`, with a VPN/firewall hint. Documented in SERVICE_DNS.md and INSTALLATION.md.

**Tests:** `FixtureRuntime.failDNSResolver` makes the probe throw. `serviceDNSReportsWhenTheHostCannotReachItsHelper` creates a container on a managed network with an `EPIPE` probe and expects a 502 naming the address, `Broken pipe` and the hint, with no container record left behind.

**Native runs, Apple Container 1.7.1, VPN disconnected:**

- Before the fix, `make test-phase2` passed with **14 native cases and both profile checks**, inventory unchanged (1 container, 1 network, 0 volumes, 30 images). This confirms the VPN, not DockAir or the bridge-reuse fault, caused the earlier deaths.
- After the fix, `make test-native FILTER=nativeServiceDNSAndCompose` passed (61.2 s).

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean `swift format lint --strict`, and **530 Swift tests** passing.

**Not verified:** the `SO_NOSIGPIPE` path was not rerun with the VPN connected. Its effect is read from XNU source, and the error message is covered only by the fixture.

## Classic archive images load one native call at a time (2026-11-15)

**What failed:** the first native run of `nativeDockerLoadClassicArchive`, against the first version of classic-archive loading (one layout with a descriptor per name), failed: `docker load` returned 1 with `NSCocoaErrorDomain Code=516 "062964a6..." couldn't be copied to "<uuid>" because an item with the same name already exists`. The blob was the image config (627 bytes, byte-identical to the cached `alpine:3.22` config, so already in Apple's store). With one tag the same load succeeded.

**Cause, read in Apple's containerization 0.54.0 source** (`.build/checkouts/containerization`): `ImageStore.load(from:)` (`ImageStore+OCILayout.swift` lines 74-109) opens one ingest session and runs an `ImportOperation` for every descriptor of `index.json` into the same ingest directory. `ImportOperation.fetch` (`ImageStore+Import.swift` lines 185-196) copies a blob the content store already has into that directory with `FileManager.copyItem`, which fails with `EEXIST` when an earlier descriptor of the same load already placed it. So two descriptors naming a stored blob fail in one load: two tags of one image, or two images sharing a stored layer or config.

**Fix:** each distinct image gets its own layout with exactly one descriptor, packed and loaded one at a time with `loadImages`, and its other names applied afterwards with the runtime's `tag` from the reference the load returned (`LegacyLoadPlan.load`). Layouts share blobs by hard link; each tar is built just before its load and removed after it. Packing, all loads and all tags share one five-minute deadline. A failing load, a failing tag or a loader answer other than one image per call removes the references this request created, newest first; a tag a load replaced cannot be restored. `Loaded image` lines and `load` events come only after every image is in the store. The OCI-layout path is unchanged and probably has the same defect for Docker 25+ multi-tag saves of stored images; it is recorded as a known gap in COMPATIBILITY.md and was not tested or fixed here.

**Unit tests:** `FixtureRuntime` now records each `loadImages` and `tag` call in order and can queue per-call load results and fail the Nth load or chosen tags. New and changed tests in `ImageLoadLegacyTests`: one native load per image with a one-descriptor index naming only the first tag and the other names applied by tag in order between loads (`legacyLoadMapsEveryImageTagAndLayerInOrder`), entries with the same manifest loaded once (`legacyLoadLoadsEntriesWithTheSameManifestAsOneImage`), and rollback for a failed second load, a failed tag and a loader answering two images (`legacyLoadRemovesWhatItCreatedWhenALaterNativeStepFails`, which also asserts no `Loaded image` line). The symlink, untagged, moved-tag and Docker CLI tests were updated to read one layout per image (the CLI test now sees 7 native loads for its four successful `docker load` runs and the three tag calls).

**Native runs, Apple Container 1.7.1, cached `alpine:3.22`, nothing pulled, every container `--network none`:**

- `make test-native FILTER=nativeDockerLoadClassicArchive`: passed (1 test, 3.351 s). One image with two tags: both tags report `Loaded image`, `docker image inspect` gives one ID and `linux/arm64` for both, `cat /etc/alpine-release` and `echo second` run from the two tags.
- `make test-native FILTER=nativeDockerLoadClassicImagesSharingAStoredLayer`: passed (1 test, 2.147 s). Two images in one archive: the first uses alpine's stored config, the second a config that differs only in `Env`, and its layer is a symlink to the first's. Both load and run; the first prints an empty `LEGACY_VARIANT`, the second `b` and the Alpine release.
- Afterwards `container image list` and `container list --all` showed nothing named `dockair-test` or `legacy`; each test removes only its own tags and containers.

**Final `make check`:** exit 0 with **166 Node tests**, **15 Bun tests**, clean syntax and `swift format lint --strict`, and **529 declared Swift tests** in one passing run with zero failures (59 opt-in native skips, now including both classic-load native tests).

**Not verified:** the OCI-layout multi-tag failure is inferred from the same Apple source, not reproduced. A mid-sequence failure against the real loader (rollback with real references) was exercised only with the fixture runtime. `docker images` reporting the manifest digest as the ID of a loaded classic image is still unchecked natively. The five-minute deadline across the sequence is untested.

## Classic Docker archives in `docker load` (2026-11-15)

**Implemented:** `POST /images/load` / `docker load` converts an archive that has a `manifest.json` and no `oci-layout` or `index.json` into an OCI layout in the same staging workspace and hands that to the existing native load, so every listed image loads. Archives with either OCI file take the old path unchanged. The contract, mapping and deviations are in [COMPATIBILITY.md](COMPATIBILITY.md); the code is `ImageLoadLegacy.swift`, with `extractBuild(recordSymlinks:)` and the `packImageLayout` and `moveIntoBlobs` changes in `Build.swift` and `ImageLayout.swift`.

**Moby behavior was read from v26.1.0 source, not memory:** `image/tarexport/load.go` (`Load` 31-156, `legacyLoad` 216-272, `loadLayer` 173-206, `setLoadedTag` 208-214, `safePath` 372-374, `validateManifest` 417-425), `image/tarexport/tarexport.go` (`manifestItem` 18-24), `image/tarexport/save.go`, `image/image.go` (`NewFromJSON` 288-301), `image/image_os.go` (`CheckOS` 13-18), `image/store.go` (`Create` history check 135-150), `api/server/router/image/image_routes.go` (`postImagesLoad` 242-256), and `daemon/images/image_exporter.go` (`LoadImage`). `docker/docker` v24.0.9 `image/tarexport/save.go` was read for the symlink.

**Where the source differs from the brief:** v26.1.0's `save.go` writes no symlinks and no `<id>/layer.tar` directories. It writes `blobs/sha256/<digest>` files, an `oci-layout` and an `index.json` beside a `manifest.json` whose `Layers` point into `blobs/` (lines 182-350, 460-555), and de-duplicates layers by diff ID in memory (`savedLayers`). So a Docker 25-or-later archive always has the OCI layout and never needs conversion. The symlinked duplicate layer is the format of Docker 24 and earlier: v24.0.9 `save.go` names layers `<id>/layer.tar` (line 214), configs `<sha256>.json` (218) and writes `os.Symlink(relPath, layerPath)` to the first copy of a layer with the same diff ID (371-375). That older source is what the symlink support and its tests follow. In Moby, layers may also be compressed (`loadLayer` runs `archive.DecompressStream`, 196), the image ID is the config digest (`imageStore.Create`, 118-122), the load event is logged per image (140), errors after the status line are JSON in a `200` response (`postImagesLoad` 252-253), and `quiet` only removes layer progress (31-35, 183-192).

**Decisions:** the Docker v1 `repositories` format (`legacyLoad`) is `501`: it needs a parent chain and `MakeConfigFromV1Config` conversion, and no current tool writes it. Symlinks are never created on disk: `extractBuild` with `recordSymlinks` returns each link's path and target text and refuses any later entry at or beneath a link; the converter resolves one link, lexically, to a regular file the extractor wrote. Layers are decoded with the import path's `stageRootfsLayer`, so zstd is `501` and each layer gets the import header walk.

**Validation:** `ImageLoadLegacyTests` (12 tests, one of them `archivesWithAnOCILayoutTakeTheOCIPathEvenWithAManifest`) and `legacyLoadDockerClient` in `LegacyLoadClientTests`: one tagged image with config and layer bytes preserved and the converted layout (not the upload) reaching the loader; several images, several tags and layer order; a duplicate layer as a symlink (and as a second copy) stored once; untagged images named by digest and Moby's `Loaded image ID` rule for the last entry; a moved tag and an orphaned image; gzip and bzip2 layers, a gzip upload and a diff ID checked over the decoded bytes; case-insensitive manifest fields; `quiet`; the OCI path winning over a malformed `manifest.json`; 27 malformed-archive cases (two of them the 8 MiB manifest and config limits); 11 symlink cases (outside, deep outside, absolute, empty target, directory, own directory, missing, chain, entry beneath a link, link over a file, link to a symlinked directory) plus the accepted one; the 1,024-image and 4,096-name bounds; and `legacyLoadDockerClient`, which runs the real Docker CLI (`docker load --input`, `--quiet`, standard input, an untagged image, two rejections) through `scripts/tests/fixtures/legacy-load-client.mjs` against an archive the test writes itself. Every rejection case asserts that `loadImages` was never called and no staging directory remains. `ImageLoadTests` changed one row: `manifest.json` of `[]` is now `400` instead of `501`, and `repositories` alone and an unrelated tar are `501`.

**Native test (its first run failed; see the section above):** `nativeDockerLoadClassicArchive` in `NativeLegacyLoadTests.swift` takes the cached `alpine:3.22` through the gateway's `docker save`, rewrites the OCI layout into a classic archive in memory (plain layer tar, `manifest.json` with two new tags), runs `docker load`, checks both tags name one `linux/arm64` image, runs `cat /etc/alpine-release` and `echo` from the tags, and removes only the two tags and two containers it created. It is skipped without `DOCKAIR_TEST_RUNTIME`; run it with `make test-native FILTER=nativeDockerLoadClassicArchive`. It was not run in the first commit because another agent held the native VMs.

**Environment:** macOS with Swift 6.4.2, Docker CLI from `/opt/homebrew/bin/docker`, Node 26.2.0, Bun. Fixture runtime only; no `container` command and no native test was run.

**Final `make check`:** exit 0 with **166 Node tests** and **15 Bun tests** passing, syntax and `swift format lint --strict` clean, and **526 declared Swift tests** reported as one passing run with zero failures (58 skips are the opt-in native tests, including `nativeDockerLoadClassicArchive`).

**Not verified (first commit):** the native test had not run, so Apple's loader accepting several descriptors with one manifest digest and different names was assumed; the first native run showed it fails, which the section above fixes. An uncompressed tar layer media type in a converted layout now loads and runs natively; `docker images` showing the manifest digest as the ID of a loaded image is unchecked natively. The 512 MiB total across decoded layers, the entry limit per layer and the five-minute deadlines are not exercised by these tests; they reuse `stageRootfsLayer` and the load path, whose bounds import tests cover with smaller limits. xz layers use the same decoder as imports and have no load test of their own. Staging use was not measured; the claim that plain layers are moved, not copied, is from the code. Moby's "already exists, renaming the old one" message and its per-layer progress are not produced.

## Tag event for tagged `docker import` (2026-11-15)

**Change:** a tagged `docker import` now emits Moby's `image` `tag` event, then the existing `import` event. Both fire only after the native load and readback succeed. An untagged import emits `import` alone, as before.

**Moby v26.1.0, read from source:** `daemon/images/image_import.go` lines 82-88 call `TagImage` when `newRef != nil` and log `import` afterwards. `daemon/images/image_tag.go` line 20 logs `tag` through `LogImageEvent(imageID.String(), reference.FamiliarString(newTag), events.ActionTag)`, so the actor ID is the image ID and the `name` attribute is the familiar reference. `daemon/images/image_events.go` lines 11-28 show the attributes: the image's labels plus `name`.

**Validation:** `taggedImportEmitsMobysTagEventBeforeImport` (three references: `busybox`, `team/app:2`, `example.com/team/app`) and `taggedImportEmitsNoTagEventWhenTheImportFails` (a native readback failure and a malformed upload emit nothing). `swift test --filter ImageImportTests` passed 30 of 30 tests.

**Not mirrored:** Moby's event attributes also carry the image's labels; neither the `tag` nor the existing `import` event does. The separate `POST /images/{name}/tag` event still uses the target reference as its actor, which this change does not touch.

## Docker image import (2026-11-14)

**Implemented:** `POST /images/create?fromSrc=-` / `docker import` and `docker image import`. The body, a root filesystem tar, becomes a one-layer native image through the commit path's OCI-layout assembly (now `ImageLayout.swift`) and the commit `--change` parser over an empty configuration. URL sources return `501`; the gateway fetches nothing. The contract and its deviations are in [COMPATIBILITY.md](COMPATIBILITY.md#supported-surface).

**Moby behavior was read from v26.1.0 source, not memory:** `api/server/router/image/image_routes.go` (`postImagesCreate`, lines 36-156), `daemon/images/image_import.go` (29-90), `daemon/containerd/image_import.go` for comparison, `api/server/httputils/form.go` (`RepoTagReference`, 47-77), `builder/dockerfile/builder.go` (`validCommitCommands` 30-42, `BuildFromConfig` 323-374, shared with commit), `image/image_os.go` (`CheckOS` 13-18), `pkg/archive/archive.go` (`DetectCompression` 182-196, `DecompressStream` 235-288), distribution/reference v0.5.0 and containerd platforms v1.7.15 (the versions in Moby's `vendor.mod`), and docker/cli v26.1.0 `cli/command/image/import.go` plus Moby's `client/image_import.go` (the CLI sends the whole reference as `repo`, an empty `tag`, and `fromSrc=-` for a file or stdin).

**Where the source differs from the brief:** import and commit share one `changes` allow-list, so there is no separate import set. In Moby, `fromImage` wins over `fromSrc` (the old DockAir `501` for any `fromSrc` is gone). The default message is `Imported from -`, because `src` is `-`. The graph-driver import writes `Comment` and one history entry with `created` and `comment` only. Relative `WORKDIR` handling, which import exercises on every use because its configuration starts empty, was fixed first in its own commit (above).

**Security finding, and the first version's hole:** the first version of this feature rewrote the upload with `tar --format=pax -cf - @upload`. `bsdtar` auto-detects filters and formats, and one format is mtree, whose `contents=` keys read host files. Reproduced on this host: a gzip-compressed spec `stolen type=file mode=0644 contents=<path>` made `tar @spec.mtree.gz` exit 0 and `tar -xOf out.tar stolen` print the host file, so an untrusted `docker import` could have copied any file the gateway user can read into an image layer. A check on the first header block cannot be made sufficient, because libarchive chooses filters and formats by its own bidding (it has a uudecode filter among others, which this review did not reproduce), and that is not something to out-guess. The upload now never reaches `bsdtar` or another auto-detecting reader. Compressed bodies are decoded by `gzip -dc` on stdin (`/bin/sh -c 'exec /usr/bin/gzip -dc < "$1"'`, environment `PATH=/usr/bin:/bin`), which decodes gzip, bzip2 and xz here (checked with `cmp` against the source tar) and exits nonzero for truncated input (1 or 2) and trailing garbage (2); any nonzero exit is `400`. The decoded tar is the layer blob byte for byte, and a header walk (`validateRootfsArchive`) accepts only what Apple's unpacker, which reads with an explicit `.paxRestricted` format and the media type's filter (`EXT4Unpacker.swift` lines 113-114 and 132-136), will read the same way. `/usr/bin/tar` is used only in tests, on trusted fixtures, to build inputs and list layers.

**Absolute paths:** accepted, as in Moby. Apple's `preProcessPath` (`Formatter+Unpack.swift` lines 99, 124 and 178-189, read in source) strips the root of every entry path and hardlink target before use and rejects a leading `..`; the walk also rejects `..` anywhere, which is stricter than Apple. Pinned by `importAcceptsPaxPathsGNUBase256SizesAndAbsoluteNames` and `importKeepsLinksDevicesFifosAndLongNamesInTheUploadedBytes`.

**Environment:** macOS 27.2.1 (build 26B131), `/usr/bin/tar` bsdtar 3.5.3 with libarchive 3.7.4, Swift 6.4.2, Docker CLI 29.9.3, Node 26.2.0, Bun 1.4.4. `gzip` is Apple's `/usr/bin/gzip`; there is no `/usr/bin/xz`.

**Validation:**

- New Swift tests: 30 declared (29 run, plus the opt-in native test): 28 in `ImageImportTests` (reference, platform and compression tables, empty/tagged/untagged configurations, each `changes` instruction and rejected ones, message default and override, platform handling, plain/gzip/bzip2/xz, zstd and non-tar rejection, empty body, links/devices/FIFOs kept verbatim, unsafe entries, decompression-bomb and entry bounds, a body one byte over 512 MiB, URL sources, rollback on loader failure, wrong count and bad readback, the `import` event, and the pull path over a real socket with fromImage/fromSrc/neither and the body limits) and `importDockerClient`.
- Regression tests for the hole, `importNeverHandsAnUploadToAnAutoDetectingReader`, send a gzip, bzip2, xz and plain mtree spec whose `contents=` names a file holding a marker, gzip inside gzip, a uuencoded tar and a gzip of it. Each returns 4xx through the gateway and directly through `stageRootfsLayer`, `loadImages` is never called, and the marker appears in no file under the test directory. The same mtree reproduced the leak through `tar @` by hand, so the test input is real.
- `importReadsGNUTarLongNamesAndLongLinkTargets` imports a `/usr/bin/tar --format=gnutar` archive built from a fixture directory, after checking it contains `L` and `K` entries and GNU magic; the layer equals the upload and the names are validated. `importValidatesEffectiveLongNamesAndTargets` pins each rejection (long name and long link with `..`, pax path and linkpath with `..`, `hdrcharset`, sparse, out-of-range pax owner, global pax, an `L` entry with no entry or in a ustar header, sparse and multi-volume entries, a v7 header, garbage after one end block, a hardlink with a body, base-256 sizes that wrap to a negative number or reach past the file, and an entry carrying both a pax and a GNU long name or link target). The last two groups were added in review: an unchecked base-256 size could drive the walk's offset negative and trap the gateway process, and mixed long-name forms let the checked name differ from the one a reader uses.
- `importDockerClient` drives the real Docker CLI (file, stdin, gzip, `--platform`, `-c`, `-m`, four failures) through `scripts/tests/fixtures/import-client.ts` under Bun.
- Final `make check`: **166 Node tests**, **15 Bun tests**, syntax and strict Swift formatting, and **510 declared Swift tests**: **456 passed, 54 native opt-in skips, zero failures**, including the events work on `main` that this branch is rebased onto.
- Native, on Apple Container 1.7.1: `make test-native FILTER=nativeDockerImportRoundTrip` passed (1 test, 3.9 s). It exports a container from cached `alpine:3.22`, imports the tar with `CMD`, `ENV` and `LABEL` changes and a message, runs the imported image and reads the exported marker, checks the configuration, architecture and single history entry, then imports again untagged and finds that ID in the dangling list. So Apple's loader accepts the generated layout and the top-level `comment` field, and a container boots from an imported image. `make test-native FILTER=nativeDockerCommitRoundTrip` also passed (1 test, 3.6 s) on the same tree, covering the layout assembly commit now shares with import. The apiserver was stopped beforehand; it was started with `container system start --disable-kernel-install` for these two runs. Afterwards the native inventory held only the pre-existing stopped builder and the default network, with no test images left.

**Not verified:** the five-minute deadlines and the `504` mapping are untested. Device nodes and FIFOs not reaching a container's root filesystem is a source reading only. A tar whose first block is a valid ustar header but whose name field is text such as `begin 644 x` is accepted as the tar it is; Apple reads it with an explicit format, so no uudecode applies, but that was not run natively. Compressed and GNU-format imports were not run natively (the native case uses a plain `docker export` tar). The full native matrix was not run.

Evidence (ignored, under `.build/temp/`): `import-make-check.log`, `import-native.log`, `import-native-commit.log`.

## Commit WORKDIR normalization (2026-11-14)

**Root cause:** `commitChanges` built a relative `WORKDIR` as `(current.isEmpty ? "/" : current) + "/" + argument`, so a change with no current directory (the usual case, because `changes` start from the request body, not the image) produced `//app`, and an absolute argument was stored uncleaned. Moby 26.1.0's `normalizeWorkdir` ([dispatchers_unix.go](https://raw.githubusercontent.com/moby/moby/v26.1.0/builder/dockerfile/dispatchers_unix.go) lines 16-26) is `filepath.Join("/", current, requested)` for a relative path and `filepath.Clean(requested)` for an absolute one.

**Fix:** `cleanedAbsolutePath` is Go's lexical `Clean` for slash-separated absolute paths, and the `WORKDIR` case uses it for both forms. Nothing else in the change parser moves.

**Validation:** `commitWorkdirChangesFollowMobysNormalizeWorkdir` (eight cases: empty and nonempty current directory, `..`, `.`, repeated and trailing slashes, root) and `commitRelativeWorkdirChangeWithoutACurrentDirectoryIsRooted`, which commits through the gateway and reads the OCI configuration. `swift test --filter commit` passed **12/12** tests (the ten earlier commit tests plus these two); before the fix the table test failed 7 of its 8 cases. The full gate is recorded with the import commit above this one. The existing `commitChangesApplyTheDockerfileSubset` still passes (a relative `WORKDIR app` over `/srv` is `/srv/app`). Native commit was not run.

## Bounded event history for `since`/`until` (2026-11-14)

**Summary:** `GET /events` rejected `since` and `until` with `501`. It now replays a bounded in-memory history, then continues live or ends, following Moby 26.1.0. Semantics were read from the pinned source (`daemon/events/events.go`, `api/server/router/system/system_routes.go`, `api/types/time/timestamp.go`), not a live Docker daemon; the exact rules and the deliberate differences (`400` instead of Moby's `500` for malformed values, no replay/live duplicate window, replay outside the 64-event live buffer) are in [COMPATIBILITY.md](COMPATIBILITY.md). History is memory only and is lost when the gateway restarts. Logs `since`/`until` are unchanged and still unsupported.

**What ran:**

- `make check`: **166 Node tests**, **15 Bun tests**, syntax checks and strict Swift format lint passed; **478 declared Swift tests, 425 successful named tests and 53 opt-in native skips, no failures** (the previous record was 450 declared, 397 successful, 53 skips). Native opt-ins were not set, so no native VM, `container` CLI or service was touched.
- New tests: `EventWindowTests` (every accepted form: integer, signed, fractional with 1 to 10 digits, empty and `-1` as unset, signed fraction carry; thirteen malformed inputs with Moby's `strconv` text; since-after-until with raw values; past, present and future `until`; `UnixNano` wrap), `EventHistoryTests` (256-event ring eviction, inclusive bounds, oldest-first order, `until=0` unbounded quirk, filter on replay, scan stop at first older event), `EventStreamTests` (gateway level: `400` before subscribing, validation before filters, live-only without bounds, past `until` ends after replay, future `until` streams then ends at the deadline, far-future `until` (including the largest accepted value, `9223372036854775807.999999999`) stays open until the client leaves, `since` replay then live in order, no loss or repeat at every one of 61 replay/live splits and under a concurrent emitter, full-ring replay not tripping the live buffer, slow live subscribers still disconnected, type/event/container/label filters on replay and live) and `EventStreamClientTests` driving the real Docker CLI (`docker events` with RFC 3339, Unix, fractional and duration bounds, filters, an `--until=-2s` run that replays, streams a live `volume create` and exits by itself) plus raw API checks for the NDJSON fields and three `400` messages, through `scripts/tests/fixtures/events-client.ts`.
- A first draft of the replay/live boundary test subscribed only after all events had been emitted, so it exercised nothing; this was found by printing the replay size per round (always 60) and replaced by deterministic splits and a genuinely concurrent emitter.

**Not verified:** behavior against a live Docker daemon, a native VM or Apple Container (none applies: events originate in the gateway), very large or long-running event volumes, and clock changes during a run. Remote CI was not run.

Evidence (ignored, under `.build/temp/`): `events-history-make-check.log`.

## Image inspect and info identity consistency (2026-11-14)

**Summary:** the grouped image-list follow-up now makes `/info.Images` count distinct native descriptor IDs and makes `/images/{name}/json` expose all matching tag/digest references. This increment was verified on `main` from base `ebccdee`, alongside the preserved ONBUILD, Compose rebuild and image-list work.

**Root cause and reproduction:** `/info` counted `runtime.images().count`, although that native inventory is reference-centric. Inspect passed one resolved native entry straight to `imageInspect`, whose reference splitting only knows that entry's name. A static fixture with two tags and a digest alias sharing one ID, plus a separate-ID control, produced **five issues across two failing tests**: an image count of four instead of two and incomplete reference arrays for tag/full-ID inspection. No native race was needed to reproduce either defect. Prior grouped-list tests covered the list endpoint, not these consumers.

**Fix:** `imageIdentityGroups` and `imageGroupReferences` now serve the related metadata paths without changing mutating routes, disk usage or shared `imageInspect` translation. Inspect preserves the authoritative lookup's config/platform/other fields and replaces only its sorted, deduplicated reference arrays. Named inspection takes its inventory after resolving metadata; if that ID is absent, references are empty rather than fabricated. ID/prefix inspection resolves one exact store reference from one inventory, then verifies the complete ID after lookup; a moved tag yields `409` instead of silently returning another image. Missing and ambiguous ID prefixes still fail before lookup. Identity checks reject missing, empty and nonstring IDs, not arbitrary digest syntax. The snapshot/lookup pair is **not atomic**, and named inspection now adds one O(native-reference-count) inventory scan. This protection is inspection-only, not a claim about concurrent image mutations.

Semantics were checked against pinned Moby 26.1 [image details references](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/image.go), [CountImages](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/service.go) and [system info](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/info.go), not a live Docker daemon.

**Validation:**

- **21/21 successful named, unskipped focused tests**: eight identity/API/CLI tests plus all thirteen previous grouped-list tests. Coverage includes tag/digest/full-ID/short-ID inspection, exact store key versus display name, separate identities, sorted/deduplicated aliases, authoritative lookup metadata, an absent post-lookup snapshot ID, empty inventories, presence/type errors, platform errors, ambiguous/missing IDs, moving-tag rejection, one snapshot/one lookup and no accounting. The new TypeScript/Bun fixture exercises real Docker CLI `info`, list and inspect through a private socket and private Docker configuration.
- Read-only native `nativeImageIdentityMatchesExistingCatalog`: **3.303 s**, exactly one successful unskipped xUnit testcase. `/info` and listing agreed on **17 IDs across 30 existing references**. Both reference and full-ID inspection returned the selected image's **two aliases**. The exact reference/ID inventory matched before and after. Observed inspect times were **0.556 s** by reference and **0.523 s** by ID; these are single-run observations, not performance guarantees. No native fixtures, gateway server or reconciliation were started.
- Final `make check`: **166 Node tests**, **15 Bun tests**, syntax/strict Swift formatting and **450 declared Swift tests** passed; **397 successful named tests, 53 native opt-in skips**. Native opt-ins were removed for this gate. Sol implemented the production change; Terra supplied API/CLI tests; parent integration added the exact-store-key/native checks and executed verification. Read-only cross-reviews confirmed test isolation and coverage; a review wording concern was resolved by documenting presence/type checks rather than claiming full digest-syntax validation. Remote CI was not run.

**Integration failure retained:** the first combined run selected twenty tests and failed three assertions in `imageIdentityInspectErrorsAndMovingTag`. Missing/empty/nonstring identity in a resolved object without variants reached platform validation first, yielding `404` instead of `502`. Identity validation now runs before platform interpretation. The valid-image/unavailable-platform control still returns `404` before reading the inventory; the full focused suite then passed. No assertion or timeout was weakened.

A pre-increment hash manifest preserves evidence for the earlier pending work. During implementation and verification, no native image tags, pulls, loads, VM creation, image builds, BuildKit cache writes, pruning, service changes, installation, commit or push occurred. The existing builder was not stopped or reconfigured. The separate native gate is `DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_IMAGE_IDENTITY=1 make test FILTER=nativeImageIdentityMatchesExistingCatalog`; it requires an already-running service and an existing multi-reference arm64 image.

Evidence (ignored, under `.build/temp/`): `image-identity-pending-baseline.json`, `image-identity-red.log`, `image-identity-focused-run1.log` (validation-order failure), `image-identity-focused-run2.log` and `image-identity-focused-run2-swift-testing.xml`, `image-identity-native-readonly.log` and `image-identity-native-readonly-swift-testing.xml`, and `image-identity-make-check.log`.

## Digest-grouped image listing (2026-11-14)

**Summary:** `GET /images/json` returned separate summaries for aliases of the same native image ID. A digest-only alias could also select a tagged image under `dangling=true`. The fix, verified on `main` from base `ebccdee`, groups references before projecting Docker summaries; the earlier native ONBUILD/Compose rebuild work remains preserved.

**Root cause:** `listImages` filtered each `runtime.images()` reference independently, then mapped each through `imageSummary`. The latter correctly splits one reference but cannot discover aliases belonging to the same descriptor. Existing dangling coverage used separate tagged and untagged IDs, so it missed mixed references sharing one ID. `/system/df` already grouped IDs; image listing did not. Static fixtures reproduced both failures with unchanged production code while the distinct-ID control passed, ruling out a native tag-motion race as a prerequisite.

**Fix:** one native snapshot is grouped by exact descriptor digest. Reference arrays are projected, deduplicated and sorted; canonical store-reference selection keeps metadata independent of input order and reference filtering. Dangling classification follows projection, matching [Moby 26.1's image-list path](https://github.com/moby/moby/blob/v26.1.0/daemon/images/image_list.go): projected tags exclude `true`, entirely unnamed rows exclude `false`, and digest-only rows may satisfy either. The route validates malformed filters and contradictory/invalid dangling values before native reads, rejects missing/empty/nonstring native IDs with `502`, and sorts by creation time then ID. No mutating image route, prune logic, disk-usage accounting or shared translation helper changed. Full Docker `FamiliarMatch` normalization and image ancestry remain outside scope; the precise bounded contract is in [COMPATIBILITY.md](COMPATIBILITY.md).

**Validation:**

- Original red run: **two failing regressions and one passing distinct-ID control**. Final focused run: **13/13 successful, named, unskipped tests**, including the real Docker CLI through a private fixture gateway/configuration and a new TypeScript/Bun fixture. Tests cover combined references, deduplication, projection-before-dangling, digest-only versus unnamed IDs, reference OR/label AND, inactive sets, invalid input before native access, deterministic metadata/order, and one snapshot without image lookup/accounting.
- Read-only native acceptance `nativeImageListGroupsExistingReferences`: **2.976 s**, exactly one successful unskipped xUnit testcase. The existing Apple Container 1.7.1 catalog contained **30 references, 17 native image IDs and four multi-reference IDs**. Every grouped row's reference arrays matched the SDK catalog, and the exact reference/ID inventory was unchanged afterward. The test neither starts/reconciles a gateway server nor creates native fixtures. Repeat individually with `DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_IMAGE_LIST=1 make test FILTER=nativeImageListGroupsExistingReferences`.
- Final `make check`: **166 Node tests**, **15 Bun tests**, syntax and strict Swift formatting passed; **441 declared Swift tests, 389 successful named tests and 52 opt-in skips**. Native opt-ins were removed from the full-gate environment. Sol implemented the list path; Terra supplied API/CLI tests; parent integration added the native read-only check and executed the gates. Both completed final read-only cross-reviews with no blocker within the documented bounds. Remote CI and comparison against a live Docker daemon were not run.

**Integration breadcrumbs:** the first nine focused tests passed. Expanded tests initially failed compilation because an actor property read and nested throwing expressions were placed inside Swift Testing macros; the test helper now awaits/evaluates those values before asserting. The next run passed all 12 API tests but exposed an extra inherited `alpine:3.22` fixture row in the CLI's exact default-row assertion. Explicitly initializing the CLI fixture inventory removed that unintended input; all 13 then passed. Neither correction changed production behavior, and the failed logs are retained.

During implementation and verification, no native image tags, pulls, loads, VMs, image builds, BuildKit cache writes, pruning, service changes, installed-binary replacement, commit or push occurred. The existing builder was not stopped or reconfigured. Earlier native/rebuild work and its failure evidence remain intact.

Evidence (ignored, under `.build/temp/`): `image-list-red.log`, `image-list-first-green.log`, `image-list-focused-final.log` (compile failure), `image-list-focused-run2.log`/XML (CLI fixture-input failure), `image-list-focused-run3.log` and `image-list-focused-run3-swift-testing.xml`, `image-list-native-readonly.log` and `image-list-native-readonly-swift-testing.xml`, and `image-list-make-check.log`.

## Native ONBUILD and Compose Watch rebuild (2026-11-14)

**Result:** the ONBUILD implementation was committed locally as **`ebccdee`**, then the two separately gated native acceptance checks passed sequentially. Neither required a production gateway change. Environment: Apple Container **1.7.1**, macOS **27.0.1**, Swift **6.4.2**, Docker **29.9.3**, Compose **5.7.1**, Buildx **0.39.0**, Bun **1.4.4**, Node **26.2.0**. The user explicitly approved temporary resources, existing-builder startup and shared-cache writes. `container start buildkit` started only the existing stopped builder, preserving its image, **2 vCPUs and 2 GiB** configuration; it was left running as approved. No API-server/service switch, global Docker configuration change, image pull, cache/store prune, installation or push occurred.

| Case | Native evidence |
| --- | --- |
| `nativeCommitOnBuildOrderedOnce` | **7.552 s**; a committed source retained exact ordered triggers, the Docker-driver child build executed them once as `AB`, child inspect showed consumed triggers, and a network-isolated child returned exact `AB` bytes |
| `nativeComposeRebuild` | **42.820 s**; initial build/healthy startup, Watch readiness, one changed baked file, new app container and HTTP content, unchanged PostgreSQL/Redis IDs and `StartedAt`, and preserved seeded values |

Each passing run has xUnit proof of **exactly one named, successful, unskipped testcase**. Both restored the complete SDK inventory: **1 running builder, 1 network, 0 native volumes, 30 exact image-reference/digest pairs**. The rebuild fixture also removed its private ext4 volume files and Store records. This is inventory preservation, not restoration of BuildKit cache or unreferenced image blobs: builds write that shared cache, and cleanup deliberately uses exact-reference `untagImage(... garbageCollect: false)` rather than global collection. The app is a minimal non-root baked-content HTTP server; PostgreSQL/Redis are seeded and checked through `compose exec`, not app-side clients.

### Fixture failures and corrections retained

- ONBUILD preflight exposed unsupported Buildx `inspect --format`, reserved `io.dockair.*` ownership labels, then overlong generated container names. Each failed before workload creation and preserved its SDK inventory. The test now parses the supported `Driver:` row, uses `com.dockair.tests.*` labels, and bounds container names. Offline assertions use the real `validateCreate` and `checkName` functions.
- Swift Foundation resolves/standardizes the fixture as `/tmp/...`, while POSIX/Bun realpath returns `/private/tmp/...`. The verifier reuses the existing private-fixture guard instead of rejecting equivalent roots by raw canonical-string comparison. An offline alias regression covers this boundary.
- An anchored unqualified Swift filter selected zero cases despite exit zero. Its empty report was rejected; the corrected selector ran the exact intended case. That attempt is not counted as native coverage.
- The first actual rebuild run used unsupported fractional vCPUs. A concurrent database create finished after Compose aborted, and its first teardown left an in-use private network/volume. The guard reported the residual inventory. The exact owner-labelled container record, network/DNS helper and volume were removed through that retained private Store/gateway; later SDK baselines match the original baseline exactly. The fixture now uses whole cores and verified 256/512/256 MiB service limits. Cleanup re-inspects ownership before every bounded retry and checks inventory after `down`; it never retries failed enumeration or unknown ownership.
- The next run built successfully but timed out waiting for replacement; cleanup restored inventory. Retained Watch diagnostics then reproduced the actual error in **32.280 s**: recreation rejected an overlong temporary container name. The original 46-character project made the app name 52 characters, leaving insufficient room for Compose's recreation prefix. Only the fixture prefix was shortened (`dockairrb` plus the full random owner token); the gateway's 63-character validation was not weakened. Tests cover the longest generated recreation name. The subsequent **42.820 s** native run passed.

Both fixtures drain their private gateway before fallback native deletion or image untagging. Ownership checks include private Store records, native `io.dockair.id`, the unique test label and absence from the baseline. A suspended/failed drain cannot authorize cleanup; offline tests cover that ordering. Failure evidence remains retained. Forced immediate-child termination does not itself prove all descendants were reaped, and the drain barrier deliberately has no unsafe timeout escape.

### Offline gate and scope

Final `make check` passed **166 Node tests**, **15 TypeScript/Bun tests**, syntax/strict Swift formatting and **427 declared Swift tests** (**376 successful named tests**, with native gates disabled). New Bun tests require no package install; CI now pins Bun 1.4.4 alongside Node 26. Sol implemented the native Swift fixtures, Terra implemented the rebuild verifier/tests, and both cross-reviewed; parent integration corrected and verified the runtime contracts. Remote CI was not run.

The builder-enabled cases remain **outside the build-free Phase 2 profile**. No claim is added for arbitrary Compose stacks, simultaneous independent clients, gateway replacement during rebuild, the full native build matrix, long-running soak or the deferred upstream networking investigation.

Evidence (ignored): `.build/temp/onbuild-native-run1` through `run4` logs/XML, `compose-rebuild-native-run1` through `run5` logs/XML, `rebuild-make-check.log`, and `rebuild-builder-before.json` / `rebuild-builder-start.log`. Successful structured reports are `onbuild-native-run4-swift-testing.xml` and `compose-rebuild-native-run5-swift-testing.xml`. Retained private failure evidence: `/tmp/dockair-test-ac6cbcba2c42` (fractional-CPU run and recovered empty Store), `/tmp/dockair-test-90b9cefbad97` (initial Watch timeout), and `/tmp/dockair-test-77c40dd65267` (`watch.log` with the recreation failure); the latter two before/after SDK snapshots equal the original baseline.

## Commit ONBUILD metadata (2026-11-14)

**Implemented:** bounded one-line `docker commit --change 'ONBUILD …'` metadata, using the existing commit/export/OCI path. Changes append in order to an explicitly supplied body `OnBuild` array; the merge preserves absent/null/empty/nonempty body values without inheriting source-image triggers. Wrapper validation and body type checks precede container lookup/export. Trigger case, quoting, internal whitespace, JSON form and nested flags are preserved, but triggers are not executed. Missing/forbidden wrappers, wrapper flags, continuations and heredocs fail explicitly; the precise conservative bounds are in [COMPATIBILITY.md](COMPATIBILITY.md). Top-level `HEALTHCHECK` remains unsupported. Semantics were compared with public Moby 26.1.0 and BuildKit 0.13.2 source, not a live Docker daemon.

**Validation:** `make test FILTER=commit` passed **10/10** focused tests, including the real Docker CLI against an isolated fixture socket and captured OCI configurations. Final `make check` passed **166/166 JavaScript tests**, syntax/strict formatting and **418 declared Swift tests**. A separate final xUnit run confirmed **369 passed, 49 opt-in skips, zero failures**. Environment: Swift **6.4.2**, Docker CLI **29.9.3**, Node **26.2.0**. Sol implemented the initial production change, Terra supplied tests, and both performed read-only end-to-end reviews; final integration and execution were performed by the parent agent.

**CRLF regression caught before delivery:** the original line splitter used Swift `String.split(separator: "\n")`; CRLF is one extended grapheme cluster, so embedded CRLF remained inside a trigger and bypassed forbidden-wrapper/continuation checks. `commitOnBuildHandlesCRLFAsInstructionBoundaries` reproduced **four issues** while its LF control passed. A debugger launch was denied; permissions were left unchanged, and a standalone string differential confirmed two LF-separated instructions versus one CRLF segment. `commitChanges` now normalizes CRLF before splitting, and the ONBUILD wrapper rejects remaining embedded line breaks. The original repro and API rejection cases pass. Initial coverage exercised LF only; review supplied the missing boundary case.

**Additional-run timing failure retained:** an extra full xUnit run hit the existing one-second `subprocessOutputArrivesBeforeProcessExit` deadline; no ONBUILD test failed. The subprocess test passed alone, and a control suite excluding the three new ONBUILD tests passed with production code unchanged. Redundant OCI round-trips were reduced from six to two; exact null/empty/body-only permutations remain covered by pure merge/parser assertions. Both the final full gate and the final xUnit run passed. No timeout was increased or unrelated production code changed. These runs do not establish a unique cause or eliminate the suite's timing sensitivity.

No native VM, service restart, builder start, image pull/load/prune, global Docker configuration change, downstream trigger execution, installation, commit or push was performed. The native original-config-blob path was source-traced only. This proves metadata generation and CLI transport, not downstream build execution or native acceptance of a newly committed ONBUILD image.

Evidence (ignored): `.build/temp/onbuild-focused-final.log`, `onbuild-crlf-red.log`, `onbuild-crlf-debugger.log`, `onbuild-final-xunit.log` (the failed additional run), `onbuild-subprocess-isolated.log`, `onbuild-suite-without-onbuild.log`, `onbuild-final-gate.log`, and `onbuild-final-proof-swift-testing.xml` (all under `.build/temp/`).

## Web app + PostgreSQL + Redis stack (2026-11-13)

**Result:** the new build-free [compose-stack example](../examples/compose-stack/README.md) passed natively twice on its own (`DOCKAIR_TEST_COMPOSE_STACK=1 make test-native FILTER=nativeComposeStack`: **48.2 s**, **43.7 s**), then as case 14 of a full `make test-phase2`: **14/14 native cases** plus SDK preflight and postflight in **370 s** (`nativeComposeStack` **41.6 s**). Every pass produced its xUnit proof. Environment: macOS **27.0.1**, Swift **6.4.2**, Apple Container **1.7.1**, guest init **0.54.0**, Docker CLI **29.9.3**, Compose **5.7.0**, Node **26.2.0**. Only cached images were used; nothing was built, pulled or pruned, and the shared builder was not started.

- The verifier covers health-gated startup, PostgreSQL and Redis reached by service name, Redis list caching and counting, a Watch-delivered code edit (new worker, same container and `StartedAt`), a Watch-delivered migration applied once, `restart app` (new `StartedAt`, synced code kept, no migration reapplied), private gateway replacement while the stack and Watch run, persistence of notes, migration history and the Redis append-only counter across `down`/`up`, and `down --volumes`.
- Inventory: each standalone run and the profile postflight matched exactly — **1 container** (`buildkit`, stopped), **1 network**, **0 native volumes**, **30 image reference/digest pairs**.
- **First native run failed, and the design changed:** with migrations on a `sync+restart` rule, initial sync never applied `0001` (app healthy, all services running; 120 s settle timeout). Compose 5.7.0's `initialSync` only copies files and never restarts a service, even for `sync+restart` ([source](https://github.com/docker/compose/blob/v5.7.0/pkg/compose/watch.go)). Migrations now use `sync`, and the example's dev server applies them when they arrive. Teardown and the inventory guard passed on the failed run as well.
- The shared `NativeComposeFixture.swift` now runs both Compose verifiers. The Watch case also passed on it within the profile (**35.1 s**), and both now require an unchanged native inventory, not only unchanged images.
- Offline gate: `make check` passed **166/166 JavaScript tests** and **415 declared Swift tests (366 passed, 49 opt-in skips)**, with strict formatting. The new `compose-stack.test.mjs` drives the standard-library clients against scripted PostgreSQL and Redis peers, including the RFC 7677 SCRAM vector.

Logs (ignored): `.build/temp/compose-stack-native-run1-initial-sync-failure.log`, `compose-stack-native-run2.log`, `compose-stack-native-run3.log`, `compose-stack-make-check.log` and `compose-stack-phase2-profile.log`. The stack uses one project network, kept attached by its DNS helper, and never the built-in bridge, so its own steps do not exercise [bridge reuse](NETWORK_BRIDGE_COLLISION.md); the profile's other cases have not been re-examined against that mechanism.

## Native networking startup investigation after c14755e

The previous concurrency boundary is now reproduced without Compose Watch or a DockAir gateway. See [the networking investigation and upstream-report draft](NETWORK_STARTUP.md).

- A new opt-in `nativeConcurrentNetworkStartupIsolation` control separates app-first readiness from overlapping app/client startup. Serial mode passed, including resolver restart, each peer deletion and final inventory comparison (final guarded run: **8.039 s**).
- Overlap mode reproduced DNS/ARP failure, recovery after resolver restart, and host HTTP loss immediately after deleting the resolver while guest HTTP remained healthy. The shorter recorded run failed in **12.755 s** without long lookup retries.
- A separate native-CLI-only control used Apple's `container` executable for **every VM and network operation**. Its serial run passed; **both overlapping runs reproduced the same failure sequence**. DockAir participated only in read-only SDK inventory bookends, not in the data path or lifecycle operations.
- Every native-only run, including both failures, passed the postflight inventory guard: **1 stopped container, 1 network, 0 native volumes, 30 exact image-reference/digest pairs** preserved. No runtime service/configuration change, image pull/prune, or shared-builder start was used.
- Offline gate after adding the opt-in reproducer: **160 JavaScript tests passed; 360 Swift tests passed / 48 opt-in skips (408 declared)**. Formatting/syntax passed. Log: `.build/temp/network-startup-offline-check.log`.

The exact mechanism inside the native stack or host environment remains unestablished. No speculative production fix or global startup lock was added. A [verified standalone native-CLI follow-up](https://github.com/apple/container/issues/2051#issuecomment-6813681000) was posted on existing issue #2051 without project branding; proposed upstream PR #2357 has not been tested here. The public script passed app-first, reproduced resolver-first, then passed app-first again without service restarts (7.673 / 11.608 / 7.676 s), preserving its CLI-visible inventory. The ordering comparison also changes when the peer network is created, so it does not establish concurrency as the sole cause. Earlier references to an independent-client boundary must not be read as a proven client-count cause: startup ordering was also different in the earlier passing control.


## Phase 2 single-gateway developer baseline

**Result:** `make test-phase2` passed all **13 named native cases**, plus its SDK preflight and postflight. (A 14th case was added later; see the stack entry above.) This is the bounded [Phase 2 contract](PHASE2.md), not full native-matrix or cross-client concurrency certification. Retained local evidence: `.build/temp/phase2-profile-final.log`.

Environment: Apple Silicon, macOS **27.0.1**, Swift **6.4.2**, Apple Container CLI/server **1.7.1**, guest init **0.54.0**, Docker CLI **29.9.3**, Compose **5.7.0**, Node **26.2.0**. The user authorized refreshing the official init-image cache; no runtime default or service setting was changed. All profile workloads then used cached images, with no image builds, pruning, shared-builder start or global Docker configuration change. The existing DNS workflow may resolve `example.com`.

### Acceptance and preservation

- Standard Compose supervision, health dependencies, service DNS and multiple networks: **3/3**.
- Gateway restart/crash recovery, resolver-file recovery and ext4 data/ownership persistence: **3/3**.
- Non-root Compose Watch: **1/1**. Covered initial sync; edit/create/delete/rename; an ignored temporary file atomically renamed over the source; ignore rules; nested transfers checked by guest reads; actual top-level inotify delivery; boot-time configuration with `sync+restart`; and gateway replacement while the same Watch child and app container survived. The demo watcher is explicitly flat, not recursive.
- Published HTTP across two unrelated network/client/DNS-helper lifecycle cycles through the **same gateway**: **1/1**, with app identity and start time unchanged.
- Archive ownership: **5/5**, including incoming IDs, configured numeric/named users, the stopped workload's own account database, existing parent metadata, and usable wide Linux IDs.
- Full SDK inventory matched exactly: **1 container** (`buildkit`, stopped), **1 network**, **0 native volumes**, **30 image store-reference/digest pairs**. Test-owned resources were removed. Inventory checks run after a failed case too; a failed/unavailable guard retains private evidence and never deletes unknown resources. All 15 passes also produced structured xUnit proof of exactly one expected, unskipped, successful test; successful zero-test exits cannot count as coverage.

Apple's `container image list` and even explicit `image inspect` hide the configured infrastructure images. Earlier records of **28** image references below describe the CLI-visible inventory, not the complete image store. The new guard uses SDK `buildReference` plus descriptor digest, not display names; its native network key is `id`. A first preflight safely refused an incorrect network-field mapping before any fixture VM started; a focused schema regression now covers that key.

### Reproduced failures fixed in this continuation

**Compose Watch archive ownership:** Compose 5.7.0 sends `copyUIDGID=true`, which the old gateway rejected with `501`. `Archive.swift` and `ArchiveOwnership.swift` now validate numeric ownership, resolve configured users from the workload rather than the helper, and rewrite only sanitized repacked headers before guest extraction. No host `chown` or raw-tar forwarding was added. Regression coverage includes sentinel/invalid IDs, generated PAX ownership fields, unsafe account paths, cancellation and existing-parent preservation. False/omitted `copyUIDGID` deliberately retains the prior `--no-same-owner` behavior; this remains a documented compatibility limitation. Modern user-resolution semantics are compared with [Moby v28.5.2](https://github.com/moby/moby/blob/v28.5.2/daemon/archive_tarcopyoptions_unix.go), rather than reproducing the older named-only lookup defect.

**Offline fixture deadlock:** the enlarged archive suite made the full Swift run hang while focused archive tests passed. A sample of Swift 6.4's `swiftpm-testing-helper` showed all ten cooperative workers blocked in `FixtureRuntime.execute` → `stdin.readToEnd()`, starving the archive producer tasks. Only the fixture changed: `drainUpload` now awaits the existing asynchronous pipe reader. `archiveUploadsDrainPipesWithoutStallingCooperativeWorkers` has an independent Dispatch watchdog that closes writer ends on failure: the old code failed in **2.161 s**, the fix passed in **0.036 s**. No production I/O redesign, serialization of the offline suite or timeout increase was used. Pre-fix evidence remains in `.build/temp/phase2-swift-hang.sample`.

Final `make check`: **160/160 JavaScript tests**, **360 Swift tests passed / 47 opt-in skips** (**407 declared**), formatting/syntax and whitespace checks passed. Log: `.build/temp/phase2-final-make-check.log`. `make build` also succeeded and refreshed only the repository's `bin/dockair`; its read-only doctor reported `Runtime: ready (1.7.1, direct XPC)`. No user-installed binary was updated. Build/readiness logs: `.build/temp/phase2-release-build.log` and `.build/temp/phase2-final-doctor.log`.

### Open concurrency boundary — not fixed

Running `nativeServiceDNSResolverFileRecovery` and `nativeComposeWatch` concurrently through independently managed clients reproduced DNS lookup timeouts and a lost host HTTP path, while the Watch guest's loopback HTTP and network link remained healthy. This occurred with both init **0.52.1** and **0.54.0**. Both cases pass individually; the same-gateway unrelated-network lifecycle control also passes. The root cause is **not established**. Sequential profile execution avoids the conflicting test pattern; it is not evidence of a cross-client networking fix. Failed evidence remains in `.build/temp/phase2-pair-control.log` and `.build/temp/phase2-pair-init054.log`.

Build/rebuild Watch actions, shared-builder/cache lifecycle, arbitrary application frameworks, long-running stress/soak, a custom host event bridge, memory ballooning, and signed/notarized clean-machine distribution are outside this acceptance result.

## Scoped native continuation after guided installation

**Scope:** verified production/test code at `c80bea9` after the guided installer landed. This was a selected real-runtime check, not another full native certification. No production code or tests needed changing. Environment: macOS 27.0.1 arm64, Apple Container CLI/server 1.7.1, Docker CLI 29.9.3. All batches used fresh private gateway sockets, stores and Docker configurations, with inherited `DOCKER_*` and `DOCKAIR_*` overrides removed before setting only the selected gates.

**Cached-image boundary:** workload images were already present: `docker.io/library/alpine:3.22`, `docker.io/library/python:3.12-alpine`, and CoreDNS 1.14.7. The cached init was `ghcr.io/apple/containerization/vminit:0.52.1`, explicitly selected through `DOCKAIR_INIT_IMAGE` to avoid downloading or retagging another init image. These results therefore establish the tested configuration, not a fresh-machine/default-0.54.0-init installation. The shared `buildkit` container was stopped before and after; no builder start, build, cache prune or image garbage collection was invoked.

| Batch | Explicit test names (joined with `|` for `FILTER`) | Result |
| --- | --- | --- |
| Listing, filters and images | `nativeDockerContainerList`, `nativeDockerContainerMountFilters`, `nativeDockerContainerNetworkFilters`, `nativeDockerContainerPortFilters`, `nativeDockerContainerStateFilters`, `nativeDockerContainerSize`, `nativeDockerImageHistory`, `nativeDockerImageSave` | 8 passed, 4.958 s |
| Archives and lifecycle | `nativeDockerArchiveCopy`, `nativeStoppedContainerArchives`, `nativeDockerStatsAndExport`, `nativeDockerAutomaticRemoval`, `nativeExitObservationSurvivesDelayedConsumer` | 5 passed, 13.280 s |
| Interactive I/O, storage and ports | `nativeInteractiveDockerCLI`, `nativeDockerLinuxVolumes`, `nativeDockerAutomaticPorts` | 3 passed, 12.144 s |

**Invocation contract:** each batch used `make test-native FILTER='<exact names above joined with |>'`, with `DOCKAIR_TEST_RUNTIME` set to the installed `container` executable and `DOCKAIR_INIT_IMAGE` set to the cached init reference above. The first batch additionally set these to `1`: `DOCKAIR_TEST_CONTAINER_LIST`, `DOCKAIR_TEST_CONTAINER_MOUNT_FILTERS`, `DOCKAIR_TEST_CONTAINER_NETWORK_FILTERS`, `DOCKAIR_TEST_CONTAINER_PORT_FILTERS`, `DOCKAIR_TEST_CONTAINER_STATE_FILTERS`, and `DOCKAIR_TEST_CONTAINER_SIZE`. It selected `DOCKAIR_TEST_HISTORY_IMAGE=docker.io/library/python:3.12-alpine` and `DOCKAIR_TEST_SAVE_IMAGE=docker.io/library/alpine:3.22`. Build, stress, image-retag, Dev Containers and Testcontainers gates were unset. Confirm the named images are cached before reusing these commands; several lifecycle tests pull on a cache miss, so an explicit filter alone is not a no-download guarantee.

**What ran:** real Docker CLI list/filter/size/history/save paths; private network creation and configured/live endpoint projection; running and stopped-container archive access including ownership/mode/timestamp preservation and path/symlink refusals; guest stats and rootfs export; `--rm` and anonymous-volume cleanup; repeated delayed exit-code observation; TTY resize, signals, detach/reattach, binary stdin/EOF, burst-output backpressure and detached exec draining; ext4 ownership/read-only persistence through private gateway restart; TCP/UDP automatic port metadata and live HTTP forwarding across gateway and guest restarts. The port test briefly published a disposable HTTP server serving only its test content.

**Ownership/cleanup evidence:** captured before/after native resource IDs, every CLI-visible image reference plus descriptor digest, and the complete pre-existing container status. Compared after each batch; all comparisons matched exactly. Final state: **1 container** (`buildkit`, stopped), **0 volumes**, **1 network**, **28 CLI-visible image references**. No test-owned native resources remained. `bin/dockair doctor` finished with `Runtime: ready (1.7.1, direct XPC)`. This identity comparison is not a byte-for-byte audit of the native image store or build cache; the selected code paths did not invoke global collection/pruning.

**Safety exclusion:** the default `make test-native` selection also enables `nativeImagePrunePrimitivesUntagOneExactReference`, which calls `runtime.collectImageGarbage()` against the shared Apple image store. Although it protects referenced images, it can collect pre-existing unreferenced blobs. It was deliberately not run. BuildKit/build-cache, image retag/commit/prune, full Compose, Dev Containers/Testcontainers and stress suites were also outside this selection. In particular, fractional retention still lacks new live `buildctl` parsing/pruning evidence. Do not read these 16 passing cases as full native-matrix or release/clean-machine certification.

**Final offline gate:** `make check` passed again with native/daemon overrides removed: 107 JavaScript tests, Bash/JavaScript syntax checks, strict Swift formatting, and 370 declared Swift tests (332 passed, 38 opt-in skips; 5.947 s for Swift). `git diff --check` and the new README link target passed. Only this record and the README native-test scope warning changed.

Local ignored evidence: `.build/temp/native-continuation-before.json`, `native-continuation-after-core.json`, `native-continuation-after-lifecycle.json`, `native-continuation-after.json`, and the three corresponding `native-continuation-*.log` files. No account-level installer actions, global installation, signing/notarization, release publication, commit or push was performed in this verification increment.

## Guided installer prerequisites and explicit consent

The local installer now reports host/toolchain/runtime/Docker readiness and offers optional repairs/setup behind individual Yes/No confirmations. This extends the initial installer below: optional service, profile and Docker-context changes are now supported **only after consent**, while `--non-interactive`, `--check` and uninstall retain their no-optional-changes contract.

**Entry points and behavior:** `install.sh` sources `scripts/install-setup.sh`. Default mode prompts only on a terminal outside CI; it prefers native macOS dialogs when available, except over SSH where it uses the controlling terminal. `--interactive` explicitly permits native dialogs without a terminal, `--terminal` forces terminal questions, and `--non-interactive` declines every optional action. `--check` performs read-only prerequisite checks and exits before any prompt, build, prefix or lock write. Native defaults/cancel are No, dialogs expire after 120 seconds, and cancellation/errors/timeouts never authorize actions or trigger another prompt. AppleScript is static, with dialog text passed as arguments rather than interpolated code.

**Prerequisites/actions:** detects actual Swift compiler 6.2+ for source builds (not the preceding swift-driver version), compatible Apple CLI and running server versions (1.7.x), service readiness, and usable Docker CLI. Missing runtime/Xcode can open official pages after approval; setup does not install those packages. Missing Docker CLI can run `brew install docker` only after approval and only with existing Homebrew. Runtime startup is separately approved and disables kernel installation. Source builds still require their toolchain; declining runtime/Docker fixes permits installing the binary with an incomplete-setup warning.

**Post-install safeguards:** independently approved PATH edits keep unique private backups, preserve profile bytes, refuse symlinks/foreign ownership/conflicting markers, and do not duplicate an identical block. Gateway startup uses explicit default data/socket/runtime paths and clears ambient DockAir overrides, including the guest init image. Context selection uses the explicitly selected Docker config directory with ambient endpoint/TLS/API overrides cleared; it never repoints a mismatched existing context. No foreign endpoint/credential values are printed. A consent prompt warns when selecting a context before its gateway is ready. No automatic stop/restart/login item is added.

**Review corrections:** fixed Swift-driver/compiler version confusion, running-server version validation, backup-name collisions, false success for conflicting PATH blocks, and shell `set -e` aborts on idempotent/refused PATH edits. Helper test drivers now use `set -eu`, matching the real installer. Tests cover default-No, cancellation, native failure, timeout refusal in the static script, SSH terminal fallback, headless/CI behavior, prompt argument injection, rechecks after approved actions, profile safety, existing contexts, ambient environment overrides, and root-installer integration.

**Verification:**
- `make check`: 107 JavaScript tests passed (68 installer/setup plus 39 existing), Bash syntax checks and strict Swift formatting passed, 370 declared Swift tests (332 passed, 38 opt-in skips), 6.160 s for Swift.
- Real `./install.sh --check`: host macOS 27.0.1 arm64, Swift 6.4.2, Apple Container 1.7.1, Docker CLI all Ready. Prebuilt `--check --binary ./bin/dockair` also passed without probing Swift.
- The actual static dialog AppleScript compiled successfully with `/usr/bin/osacompile`; no dialog was displayed or clicked on the real desktop.
- Real macOS prebuilt `--non-interactive` install, execution from `/`, upgrade, and uninstall succeeded under a temporary prefix containing spaces. The temporary HOME remained empty and installed payload/link were removed.
- Approved GUI/package/service/profile/context actions were tested with isolated mocks and terminal fixtures, not performed on the user's real account. No actual Homebrew install, profile/context change, global-prefix install, service startup, publication or new native matrix was performed during this increment.

## Service recovery and per-user installer (2026-11-11)

**Service cause and repair:** `container system status` reported `apiserver is not running and not registered with launchd`, explaining the preceding XPC `Connection invalid` errors. The runtime was installed but its services were not loaded. Why they had stopped was not established. `container system start --disable-kernel-install --timeout 30` restored Apple Container 1.7.1 without downloading a kernel, reinstalling, resetting or deleting state. `bin/dockair doctor` then passed with `Runtime: ready (1.7.1, direct XPC)`. Host: macOS 27.0.1 arm64; Docker CLI 29.9.3. Apple's API service remains running; the pre-existing builder remains stopped. The shared DockAir gateway was not started or reconfigured.

**Native follow-through:** `make test-native FILTER=nativeDockerCLI` passed in 10.689 s. The revised digest-based image inspection and run path, lifecycle, exec stdout/stderr/exit code, shared volume and read-only mount, network CRUD, wait/exit inspection, and published HTTP port all ran against Apple's real runtime through a temporary gateway. Builds were not enabled. Before/after exact identities matched for containers (1, the stopped builder), volumes (0), networks (1), and image references (28). No existing resources were removed and no test resources remained. This supersedes the earlier service-unavailable boundary for the exercised native CLI path only; fractional build-cache pruning and the complete native matrix were not rerun.

**Installer:** added executable `install.sh`, installing a command at `PREFIX/bin/dockair` (default `~/.local`). Source installs invoke the existing release build; `--binary` skips the build/Xcode dependency. Content-addressed payloads are staged and hash-verified before an atomic current-symlink switch. Receipts constrain cleanup to recorded versions, whose marker, payload hash and lack of symlink traversal are revalidated. Uninstall preserves runtime data, Docker configuration, unknown files and abandoned staging directories. No `sudo`, native service changes, shell-profile edits, Docker-context changes or automatic dependency installation. Source builds can fetch missing SwiftPM dependencies.

**Installer review findings addressed:** rejected the initial broad hash-directory cleanup because symlinked directories could redirect deletion; replaced it with receipt-recorded, content-verified cleanup. Added failing-then-passing regressions for malformed receipts/markers (including unterminated trailing text), interruption before receipt creation, foreign staging-name contents, option-like paths and shell quoting. Abandoned staging files are never deleted based on names alone. Initial/upgrade failures and foreign executable/symlink refusal have isolated coverage. A fixed restrictive umask prevents permissive caller umasks from creating world-writable install files.

**Verification:**
- 27 new installer tests plus 39 existing JavaScript tests: 66 passed. The Makefile now checks Bash syntax for the installer and shell scripts as part of `make check`.
- Real macOS `/bin/bash` and actual release binary, temporary prefix containing spaces: install, idempotent upgrade, `dockair version` from `/`, and uninstall all passed; the command and owned payload were removed.
- Real default source-build install into a second temporary prefix, version invocation from `/`, and uninstall all passed.
- Final `make check`: 66 JavaScript tests, strict formatting, 370 declared Swift tests (332 passed, 38 native opt-in skips), 5.859 s for Swift.
- No installation into the user's real PATH prefix, shell modification, Docker-context selection, root operation or publication was performed. Public distribution still needs signed/notarized artifacts and clean-machine release verification; the local installer is not a `.pkg` or an automatic-login service installer. See [INSTALLATION.md](INSTALLATION.md).

## Review follow-up: cache retention and disconnected Solve cleanup (2026-11-11)

**Summary:** reviewed the build-cache increment (`3f65fed`) and the preceding native-reliability changes. Two production bugs reproduced in isolated tests: fractional cache retention was lost, and a failed error-response write could leak a Solve's active state. Both are fixed without broadening runtime ownership or hiding builder failures.

**Cache retention:** `buildCachePruneArguments` rounded the reference time down and ignored the cutoff's nanoseconds. At `now=1800000000.5`, `until=1800000000` emitted no `--keep-duration`, removing the intended half-second age restriction. It now subtracts seconds and nanoseconds separately and sends a fractional Go duration when needed. Empty `until`/`unused-for` sets are ignored, including when the other alias has a value, matching Moby 26.1's `toBuildkitPruneInfo`. Nonempty conflicting aliases still fail. Existing integer-second behavior and future-cutoff behavior remain unchanged.

**Solve cleanup:** `forwardBuildKitRPC` registered the Solve, then attempted gRPC error writes before its final `completed` call. A disconnected stream rejects those writes, bypassing completion and leaving `BuildKitSolveOrder.running(ref)` true. The catch now releases the forwarding gate and marks the Solve complete before any response write. The regression parks the rewrite, disconnects the client, and asserts that the proxy's error response failed, its handler exited, the active ref was removed, and the gate was released. A normal-completion control distinguishes this failure from general Solve cleanup.

**Why coverage missed these paths:** the prior cache translation tests fixed `now` at an integer second and did not cover fractional timestamps or empty age-filter sets. Prior ordering/retry tests used clients that consumed responses; they did not assert cleanup after the error writer itself threw.

**Other review corrections:** the native Docker CLI test now inspects, runs and optionally builds from the same Alpine digest it pulls, rather than assuming `alpine:3.22` already exists. Removed the obsolete compatibility sentence claiming build-cache reporting/prune were unimplemented. Builder exec failures still return errors rather than misleading empty-cache reports. Possible image tag/push lookup races were source-review leads only, not reproduced or changed here.

**Verification ledger:**
- Before the cache fix, `make test FILTER=buildCachePrune` failed: 10 fractional-retention assertions plus the empty-set validation error. Equal/future cutoffs remained passing controls. After the fix both tests passed; coverage includes explicit fractional timestamps, fractional reference times with a duration input, both age aliases, and a 1 ns positive interval.
- Before the Solve fix, the disconnect test failed its `running(ref) == false` assertion while normal completion passed. After the fix both passed. With the additional failed-response assertion, five repeated focused runs passed (2 tests per run).
- Final `make check`: 39 JavaScript tests passed, strict formatting passed, 370 declared Swift tests (332 passed, 38 opt-in skips), 5.916 s for Swift. An initial gate caught one overlong Swift line; it was corrected before the passing runs.
- `make build`: release build passed (96.00 s).
- **Native boundary:** installed Apple Container 1.7.1 and Docker CLI 29.9.3; read-only container/image/volume/network queries all failed with XPC `Connection invalid` because the service was stopped. No service was started and no native resources or shared cache were modified. Native CLI digest isolation, fractional `buildctl --keep-duration` parsing, and the complete native matrix were not rerun; the native evidence in the earlier sections remains historical, not validation of this patch.

## Build cache in system df and build-cache prune (2026-11-08)

**Implemented:**
- *Reporting:* `docker system df` (and `-v`) now lists the build cache held inside Apple's builder VM, which previously always showed as empty while the VM held 1.43 GB.
- *Pruning:* `POST /build/prune` prunes that cache. It serves `docker system prune`, the Docker CLI without Buildx, and Docker API clients; with Buildx installed, `docker builder prune` already reached the cache through BuildKit's own prune API over the Docker-driver socket.
- *Mechanism:* Apple exposes no build-cache API, so DockAir runs the builder image's own `buildctl` (BuildKit v0.34.1) through its existing builder exec path. `du --format '{{json .}}'` returns a JSON array; `prune --format '{{json .}}'` prints one JSON object per deleted record, and nothing when nothing matches.
- *Mapping:* records map onto Docker's `BuildCache` entries, with `Parent` below API 1.42, `Parents` from 1.42, and the deprecated `BuilderSize` total below 1.42.
- *Stopped builder:* reports an empty cache and prunes nothing.

**Moby semantics:** these follow Moby 26.1.0's [build prune route](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/build/build_routes.go), [builder-next `DiskUsage`, `Prune` and `toBuildkitPruneInfo`](https://raw.githubusercontent.com/moby/moby/v26.1.0/builder/builder-next/builder.go) and [system disk usage](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/system/system_routes.go).
- *Options:* `all` uses `BoolValue`; `keep-storage` is an integer byte count, converted to `buildctl`'s megabytes.
- *Age filter:* `until` and `unused-for` take one value each and are mutually exclusive. The value becomes a keep duration; a cutoff in the future keeps nothing.
- *Field filters:* `id` uses a prefix match; the other fields use exact match, or presence when given no value. `label` filters are accepted and ignored.
- *Errors:* a field with more than one value returns `400`.

**Verification:**
- *Unit tests:* `buildCachePruneTranslatesMobyOptions` covers 19 accepted and 9 rejected requests. `dockerBuildCacheEntriesFollowAPIVersions` covers the per-version mapping.
- *Gateway test:* `buildCacheUsesTheRunningNativeBuilder` covers a stopped builder (empty `df` and prune, with no builder exec), records at API 1.41 and 1.45, an NDJSON prune report with the exact `buildctl` arguments, a rejected filter before any exec, and `502` on `buildctl` failure.
- *Docker CLI test:* `buildCacheDockerClient` checks `docker system df` and `-v` output.
- *Updated test:* the existing API 1.41 disk-usage test now expects `BuilderSize`.
- *Live smoke test,* through a temporary gateway on Apple Container 1.7.1:
  - `docker system df` reported 1,009 records and 1.434 GB, all reclaimable.
  - Direct requests returned an empty report for a filter matching nothing, `400` for two values, a malformed `keep-storage` and `until` with `unused-for`, and a 4,096-byte report for one targeted record, which `buildctl du` then no longer listed.
  - `df` showed `BuilderSize` only at API 1.41.
- *Native test:* `DOCKAIR_TEST_BUILD=1 make test-native FILTER=nativeDockerBuildCachePrune` passed in 0.808 s. It ran a classic build whose `RUN` carries a unique token, found its cache record through `GET /system/df`, pruned it by `id` and confirmed it was gone, leaving the shared cache otherwise untouched.
- *Cleanup:* every test and probe record created during this work was pruned afterwards.
- *Full gate:* `make check` passed 39 JavaScript tests, strict formatting and 367 declared Swift tests (329 passed, 38 opt-in skips; 5.959 s for Swift).

## Native matrix failures on Apple Container 1.7.1 fixed (2026-11-08)

**Summary:** with every native opt-in and the stress test running together, the 1.7.1 matrix failed intermittently in five ways. Each was reproduced or traced. The full command now passes: three consecutive runs, the last two with every fix.

**1. Moved image tags (DockAir, Apple behavior).**
- *Reproduction:* a temporary gateway created 16 records in parallel while a private tag flipped between two cached images (`alpine:3.22`, `python:3.12-alpine`). Failures were 10/16, 9/16 and 13/16 with `invalidState: descriptor mismatch`; the control without retagging passed 16/16.
- *Location:* tagged probes put every failure in `runtime.create`, none in `runtime.image`. A first fix retried only `Utility.containerConfigFromFlags` and left 4 failures, all in `client.create`. Apple's server re-resolves the listed description in `getCreateSnapshot`, before it writes a bundle or state.
- *Fix:* `retryingImageReferenceRace` reruns config building and native create together, and DockAir's own image lookup. It allows up to eight attempts with 50 ms × attempt backoff.
- *Result:* realistic three-move bursts passed 80/80 creates over five runs. Continuous ~10 Hz retagging passed 64/64 over four runs; five attempts had left 2/16 and 3/16. No native residue remained.
- *Tests:* `imageReferenceRacesResolveAgainWithinABudget` covers the policy. `nativeCreateDuringImageRetag` runs 12 creates while another client moves the tag eight times. It failed 3 of 4 standalone runs without the retry and passed 4 of 4 with it.
- *Matrix side effect:* in the full matrix, that 12-create burst stalled Apple's API server for unrelated tests. With the test in the matrix, 7 of 7 runs stalled, including one with the tag moves disabled and one creating plain `alpine:3.22`. Without it, all 4 runs in the same configuration passed, apart from the separate CLI collision below. With only 2 creates, there was no stall. Apple holds one `ContainersService` lock across create's snapshot preparation. That this lock causes the starvation is inferred from source, not observed. The test is therefore opt-in and run alone (`DOCKAIR_TEST_IMAGE_RETAG=1`).
- *Test hygiene:* native tests no longer refresh shared tags. Three `docker pull` and six `runtime.pull` call sites now use `ensureNativeImage`, which pulls only when missing; `nativeDockerCLI` pulls by digest.

**2. BuildKit `no such job` (DockAir).**
- *Mechanism:* probes on a single Docker-driver build showed `Control.Status` forwarded at t ≈ 0. `Control.Solve` was forwarded only after DockAir's rewrite (`runtime.images()` and base preparation), 0.5–0.6 s later on an idle host. BuildKit 0.34.1 waits 6 s in `Solver.Get`.
- *Fix, step one:* a gateway-wide `BuildKitSolveOrder` holds a Status until its Solve has been forwarded or has failed. A fixture with paused image listing shows Status reaching the builder first without ordering, and after the Solve with it.
- *Fix, step two:* under load, Status still failed, because BuildKit registers the job only after the Solve resolves its session and exporters. DockAir now holds the response until data arrives, and retries `NotFound`/`no such job` every 250 ms while the Solve runs.
- *Fix, step three:* Compose/bake builds then failed with `forwarding Ping: no such job` from the gateway forwarder. Unary `LLBBridge` calls carrying `buildkit-controlapi-buildid` now get the same ordering and retry. `ExecProcess` is excluded and buffered requests are capped at 16 MiB.
- *Falsification:* disabling the retry or the bridge handling fails the corresponding fixture case and no other.

**3. Dev Containers feature staging (Dev Containers CLI).** `Failed to parse feature 'proof_0_file-path'` and `install.sh: No such file or directory` came from Dev Containers CLI 0.89.0. It stages Features in `$TMPDIR/devcontainercli/container-features/<version>-<Date.now()>`, so concurrent runs started in the same millisecond share a folder. Each workflow test now gets its own `TMPDIR`. The five Dev Containers tests then passed together.

**4. Automatic host ports (DockAir).** Bootstrap failed with `bind(...): Address already in use`. Automatic ports were allocated from 49152–65535, exactly the macOS ephemeral range (`net.inet.ip.portrange.first/last`). Apple binds published ports only at VM start, so an outgoing connection could occupy an allocated port first. Allocation now uses 32768–49151, and the unit and native port tests pass with the new range.

**5. Overlapping stress load (Apple capacity).**
- *Symptom:* with the stress test overlapping the fully enabled matrix, Apple's API server intermittently stopped answering XPC within 30 s: `containerList` timeouts and `DeadlineExceeded` across unrelated tests. This happened in 3 of 6 runs, one of them without the bridge change.
- *Contrast:* the same matrix without stress passed in every run, apart from the CLI collision above. Stress alone passed.
- *Service health:* Apple's service showed no leaks: 8 `launchd` services, the API server at 20 MB RSS with 26 threads, and only expected bundles.
- *Fix:* with `DOCKAIR_TEST_STRESS=1` and no `FILTER`, `make test-native` now runs the stress test in its own pass.

**Ruled out:** host memory (minimum free memory was 31–44% in both passing and stalled runs). Content-store garbage collection (DockAir deletes with `garbageCollect: false`). Missing image snapshots (both images kept theirs). A degraded Apple service. The teardown budget: waits peaked at 4.79 s against 15 s, and the one teardown `503` never recurred. An early 38 s log silence turned out to be idle time before a run started.

**Verification:** `make check` passed 39 JavaScript tests, strict formatting and 362 declared Swift tests (325 passed, 37 opt-in skips; 5.978 s). The full command passed three consecutive times: `DOCKAIR_TEST_BUILD`, `DEVCONTAINERS`, `TESTCONTAINERS` and `STRESS` set to 1, every container-list opt-in, `DOCKAIR_TEST_HISTORY_IMAGE=python:3.12-alpine` and `DOCKAIR_TEST_SAVE_IMAGE=alpine:3.22`. In each run the main pass had 38 passed and the opt-in retag test skipped, and the stress pass had 1 passed. Every run logged zero `no such job`, mismatch, timeout, port and feature errors, and native containers returned to Apple's `buildkit` only.

## Apple Container 1.7.1 upgrade (DockAir 0.21.0) (2026-11-08)

**Changed:** DockAir 0.21.0 targets Apple Container 1.7.x only (signed release 1.7.1, commit `a15b460`). Swift packages are pinned to apple/container 1.7.1 and apple/containerization 0.54.0; the builder shim is 0.13.3. The runtime guard now rejects 1.6.x. This is breaking: stop DockAir, run `container system stop`, install the signed package from <https://github.com/apple/container/releases/tag/1.7.1>, then run `container system start`. DockAir 0.20.0 remains the 1.6.x release. The development host was upgraded with the notarized `container-1.7.1-installer-signed.pkg` (SHA-256 `b6739caf…5a97`) and switched to the recommended kata 4.3.1 kernel (`vmlinux-6.18.56-208`) with `container system kernel set --recommended`; the previous kernel remains installed. Docker side unchanged: API 1.41–1.45; Docker CLI 29.9.3 negotiated 1.45.

**Compatibility review:** DockAir compiled against 1.7.1 and 0.54.0 without source changes. `XPCMessage.swift` and `Bundle.swift` are byte-identical to 1.6.0, so the stdio descriptor copies and stopped-archive layout checks stay. Since 1.6.1, `ClientProcess.kill` sends a Linux signal name, the same encoding as DockAir's ID-based `signalNativeProcess`. A package-consumer probe printed `vminit:0.54.0` and `builder:0.13.3` as Apple's compiled defaults, so DockAir's unversioned-tag replacement no longer fires with stock defaults. Its pins were updated to these tags. `Utility.containerConfigFromFlags` now resolves platforms from the image's runnable platforms, applies `config.toml` DNS defaults and validates resources. The last change was user-visible: 1.7 rejects memory limits below 200 MiB and CPU counts above the host core count. DockAir now calls Apple's validators in create validation and in `sandbox`, returning `400` before ports, volumes or DNS state are created (`2538ce0`, `appleResourceLimitsFailBeforeCreationSideEffects`). Temporarily removing that call made the test fail with four issues.

**Native verification:** with the 1.6.0 certification flags (`DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_DEVCONTAINERS=1 DOCKAIR_TEST_TESTCONTAINERS=1 make test-native`), the run selected 39 tests concurrently: 30 passed and 9 opt-in tests were skipped, in 122.9 s (136 s wall; 110.6 s on 1.6.0). The 30 include one fixture test whose name also matches the `native` filter. The 9 skips were the container list/size/state/mount/network/port tests, image save/history and the short-run stress; each of those also passed on 1.7.1 in other runs. `verify-exec-stream.mjs` against a temporary 0.21.0 gateway gave 5/5 exact default round trips, 24 exact `--stress` rounds and 24 exact `--native --stress` rounds, with the backpressure and cancel checks passing. Native containers returned to Apple's stopped `buildkit`, and networks to `default` only.

**Failures under the heavier opt-in load:** running every opt-in together with `DOCKAIR_TEST_STRESS=1` (39 tests, including four gateways with twelve short-lived guests each) failed twice.
- The first run had 8 failures. Five were image-store races: `nativeDockerCLI` and `nativeStoppedContainerArchives` pull `alpine:3.22`, and `nativePortAllocation` pulls `python:3.12-alpine`. Both tags had new upstream builds since 2026-10-22 (`822614ea…` → `bfe7ceb9…`, `1b668429…` → `e064671c…`). Concurrent creates therefore hit Apple's `invalidState: descriptor mismatch`, which the image store raises when a listed descriptor no longer matches the tag. Compose also correctly recreated services whose image digest changed between two `up` runs. The same check exists in Apple's 1.6.0 image service; 1.7.1's extra platform lookup widens the window.
- The other three first-run failures were two Dev Containers builds and one short-run removal that returned DockAir's "teardown still in progress" `503`.
- After the tags settled, all 8 passed when rerun together.
- A second full run with every opt-in failed 4 tests: concurrent Dev Containers/Compose workflow builds that failed within 20 ms of each other, with BuildKit's `no such job`. The builder VM did not restart, and its log shows builds continuing two seconds later. BuildKit 0.34.1 (used by builder shim 0.13.3) waits 6 s in `Solver.Get` for a solve to register (`solver/jobs.go`). These solves registered late under host contention. Whether the delay comes from the builder or DockAir's session proxy is unverified. All four tests passed in the certification-flag run above.
- No test failed in every run. Follow-ups are recorded in [UPSTREAM.md](UPSTREAM.md).

**Not re-run on 1.7.1:** the 15-minute IDE API soak, the manual Buildx/Compose/Dev Containers matrices, and the 28-case concurrent Dev Containers matrix.

**Unit verification:** `make check` passed 39 JavaScript tests, strict formatting and 357 declared Swift tests (321 passed, 36 opt-in skips; 5.999 s for Swift).

## Configured network endpoints for created and stopped containers

**Summary and root cause:** list and inspect showed an empty `NetworkSettings.Networks` for created or stopped containers on the default bridge, an unmanaged Apple network or `none`, although `network` filters selected them. `networkSettings` built endpoints only from the service-DNS branch and from Apple's live `status.networks`, which Apple clears in `handleContainerExit` when a VM stops (`ContainersService.swift`). Moby keeps endpoint entries for stopped containers and clears only operational data (`cleanOperationalData`); its list and inspect show them.

**Fix:** a shared `containerNetworkIdentities` helper maps persisted creation membership to the names and IDs already exposed: `bridge`/`dockair-default`, DockAir network names/IDs, Apple names for unmanaged networks, and `none` without an ID. Both the network filter and `networkSettings` use it. The projection seeds one entry per configured network with Moby's cleared operational fields (empty `EndpointID`, `Gateway`, `IPAddress`, `MacAddress`, zero `IPPrefixLen`), skipping networks the service-DNS branch already projected. Live attachments then overwrite exactly those keys, so running default/unmanaged entries are unchanged. Running `none` containers now also show a `none` entry, as in Moby. The service-DNS branch, top-level address/gateway and `docker network inspect` members are unchanged. The existing service-DNS retention of the container `EndpointID` while stopped remains a known difference from Moby.

**Verification:** the new `containerListAndInspectProjectConfiguredNetworksInEveryState` compares exact list and inspect endpoints for running, stopped, legacy, `none`, single/multiple DockAir-network, unmanaged and missing-native records. It also checks that every projected name and nonempty ID selects its record through `network` filters. The Docker CLI fixture now checks `{{.Networks}}` for all eight records (as sets, since the CLI joins map keys) and inspect templates for stopped versus running bridge records. The direct matcher test now expects the stopped DockAir-network endpoint. With only the seed loop disabled, these three tests failed (10 issues) and the other network tests passed. A first version of the CLI parser crashed with an index error on an empty `Networks` column under that regression, instead of recording a failure; parsing now tolerates a missing column. The focused set passed 37 tests in 0.292 s. In the first complete `make check`, the unrelated one-second `subprocessOutputArrivesBeforeProcessExit` deadline was exceeded once. It passed three isolated runs (0.004 s each), and the immediate complete rerun passed 39 JavaScript tests, strict formatting and 356 declared Swift tests (320 passed, 36 opt-in skips; 5.920 s for Swift). No subprocess code or timeout changed.

**Native verification:** the extended `DOCKAIR_TEST_CONTAINER_NETWORK_FILTERS=1 make test FILTER=nativeDockerContainerNetworkFilters` passed in 3.656 s on Apple Container 1.6.0. Never-started records listed `bridge`, `none` and the DockAir network, with inspect showing `dockair-default`, an empty `none` ID and the DockAir network ID. The bridge record was then started. Its live endpoint had the container `EndpointID`, a `192.168.` address and a nonzero prefix, and it appeared in the running-only `network=bridge` view. After `docker stop -t 1`, Apple reported no live attachments. The endpoint remained with empty operational fields and matched only with `--all`. `DOCKAIR_TEST_RUNTIME=1 make test FILTER=nativeSupervisionAndCompose` also passed in 14.491 s. It covered Compose `network_mode: none` services, whose running containers now show a `none` entry, through a second `up` without recreation, `stop` and `start`. Native containers returned to one stopped container and networks to `default` only. The service-DNS and multi-network matrices were not rerun because their projection path is unchanged; the full native matrix was not rerun.

## Container-list isolation and is-task filters

**Implemented:** the last two Moby 26.1 container-list filter keys. `isolation` is accepted without a matcher. Moby's Unix `excludeByIsolation` is a no-op because isolation is Windows-only, and DockAir is a Linux-container daemon. `is-task` uses Moby's `GetBoolOrDefault` vocabulary: exact `1`/`true` or `0`/`false`, with an empty or inactive group and conflicting values rejected as `400`, using Moby's `invalid filter 'is-task…'` message (values listed in sorted order rather than Go's map order). Unrecognized values are rejected even beside a recognized one; Moby ignores them in that case. Because DockAir has no Swarm-managed task containers, `is-task=true` selects nothing and `false` does not restrict. Parsing happens before native reads; selection stays in the per-record guard, so bound anchors are still resolved and a missing anchor still returns `404`.

Semantics were checked against Moby 26.1.0 [list filtering](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go), its [Unix](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list_unix.go) and [Windows](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list_windows.go) isolation helpers, and the [filter parser](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/filters/parse.go) and [errors](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/filters/errors.go). No live Moby daemon comparison was performed.

**Verification:** the focused task/port/network/mount/state/list/bounds set passed 50 tests in 0.248 s. Four new enabled tests cover the parser and exact error messages (empty, conflicting, case variant, unrecognized alone and beside `true`, empty string), true/false selection with array and boolean-set encodings, true with a positive limit, arbitrary and empty isolation values, the default running-only view, composition with network filters and limits, invalid shapes before native reads, missing-anchor `404` precedence and real Docker CLI output including the daemon error. Temporarily reverting the `Containers.swift` wiring made the three list-path tests fail, while the direct parser test still passed. `make check` passed 39 JavaScript tests, strict formatting and 355 declared Swift tests (319 passed, 36 opt-in skips; 6.139 s for Swift).

No native test was added: neither filter reads native state or changes which native data is fetched, and the fixture-backed CLI test already drives the real Docker CLI through the gateway.

## Container-list publish/expose port filtering

**Implemented:** `docker ps --filter publish=VALUE` and `--filter expose=VALUE`. `ContainerPortFilter` parses Moby's `PORT[/PROTO]` and `START-END[/PROTO]` grammar (default and empty protocol `tcp`) into bounded protocol/port selectors before native reads, then matches the list's existing `Ports` projection: `publish` against nonzero host `PublicPort`, `expose` against container `PrivatePort`, both with exact `Type`. A record is selected when any listed port satisfies either group, values within a group are ORed, and other filter groups are ANDed. Port selection alone does not imply `all`.

Semantics were checked against Moby 26.1.0 [list filtering and `portOp`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go), the vendored [go-connections 0.5.0 `nat` parser](https://raw.githubusercontent.com/moby/moby/v26.1.0/vendor/github.com/docker/go-connections/nat/nat.go) and [range parser](https://raw.githubusercontent.com/moby/moby/v26.1.0/vendor/github.com/docker/go-connections/nat/parse.go), the [list port projection](https://raw.githubusercontent.com/moby/moby/v26.1.0/container/view.go) and [`releaseNetwork`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/container_operations.go). Moby builds list `Ports` from `NetworkSettings.Ports`, which `releaseNetwork` clears, so its stopped containers never match; DockAir already lists configured ports in every state and reserves published host ports while VMs are stopped (`reservedHostPorts`), so its filters follow that projection. Deliberate differences: malformed values return `400` instead of Moby's untyped `500`, extra `/` or `-` segments are rejected instead of ignored, unpublished ports never satisfy `publish` (Moby matches their zero `PublicPort` for `publish=0`), and ranges are bounds instead of a per-port set. Moby's either-group OR between `publish` and `expose` is preserved. No live Moby daemon comparison was performed.

**Verification:** the focused port/network/mount/state/list/bounds set, including existing port-allocation tests, passed 56 tests in 0.338 s. Six new enabled tests cover the parser (default/empty protocol, leading zeros, port zero, full-range bounds, unvalidated case-sensitive protocols and 18 invalid forms for both keys), published TCP/UDP host ports versus container ports, multiple bindings for one container port, exposed-only ports, host/container ranges, `publish=0`, boolean sets and multiple-value OR, the cross-group OR and its AND with labels, the default running-only view, status-implied all and positive limits, API 1.41/1.45, missing-native records, bounds/label/limit/size composition, invalid values before native reads, and real Docker CLI output including the daemon error message. Temporarily reverting the `Containers.swift` wiring made all five list-path tests fail, while the parser test still passed. `make check` passed 39 JavaScript tests, strict formatting and 351 declared Swift tests (315 passed, 36 opt-in skips; 6.048 s for Swift).

**Native verification:** `DOCKAIR_TEST_CONTAINER_PORT_FILTERS=1 make test FILTER=nativeDockerContainerPortFilters` passed in 0.594 s on Apple Container 1.6.0. It created three never-started cached-Alpine 3.22 records with `--pull=never`, one CPU and 256 MiB on the default network: one with `--expose 9000 -p 127.0.0.1::80`, one with `-p 127.0.0.1::53/udp` and a port-less control. DockAir allocated both host ports at creation. CLI checks selected the allocated TCP and UDP host ports, with and without protocol, and the 49152–65535 host range per protocol; rejected the wrong protocol, the container port and the exposed-only port for `publish`; selected `expose` for 80, 9000 and 53/udp but not 53/tcp; and covered the cross-group OR, the running-only default, status-implied all, a positive limit and the `:` rejection message. No VM was started; all three records were removed and native containers returned to one stopped container. The full native matrix was not rerun.

## Container-list network filtering

**Implemented:** `docker ps --filter network=VALUE` applies Moby's network rule (an exact name key or a `NetworkID` prefix) to each record's persisted creation membership from `containerNetworkNames`, resolved against the same immutable metadata snapshot as the list. Exposed identities are `bridge` with ID `dockair-default` for the default network, DockAir network names and IDs, Apple names (which are also their IDs) for an unmanaged single network, and name-only `none`. No live attachment, native network listing or service-DNS state is read. Repeated values are ORed and other filter groups are ANDed; empty/inactive groups do not restrict selection; invalid shapes fail before native reads. Network selection alone does not imply `all`.

**Why persisted membership:** Apple Container 1.6.0 resets `ContainerSnapshot.networks` when a VM stops (`ContainersService.swift`) and has no network connect/disconnect, so live attachments cannot select created/stopped records, while configured membership stays exact for the record's lifetime. Moby keeps its endpoint map for stopped containers, but create-time endpoints start with empty `EndpointSettings` (no `NetworkID` unless the client supplies one) and `cleanOperationalData` keeps `NetworkID` after stop. DockAir deliberately matches ID prefixes regardless of start history. Semantics were checked against Moby 26.1.0 [list filtering](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go) and [container network operations](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/container_operations.go). No live Moby daemon comparison was performed. Known display gap: list/inspect still project default-network and unmanaged-network attachments only while running, so a stopped bridge record can match `network=bridge` while its `Networks` field is empty.

**Verification:** the focused network/mount/state/list/bounds set passed 38 tests in 0.270 s. Six new enabled tests cover exact names, full/short and colliding ID prefixes (`1`, a 12-character frontend prefix and `12`), `bridge`/`dockair-default`/`dockair`, name-only `none`, unmanaged Apple names, rejected `default`/case variants/name prefixes/aliases/regex-like values, the empty value, boolean sets and multiple-value OR, empty groups, the default running-only view, status-implied all and positive limits, API 1.41/1.45, missing-native records, bounds/label/limit/size composition, malformed shapes before native reads, persisted membership without a projected attachment, and real Docker CLI output. Temporarily reverting the `Containers.swift` wiring made all five list-path tests fail (`501`), while the direct matcher test still passed. `make check` passed 39 JavaScript tests, strict formatting and 344 declared Swift tests (309 passed, 35 opt-in skips; 5.999 s for Swift).

**Native verification:** `DOCKAIR_TEST_CONTAINER_NETWORK_FILTERS=1 make test FILTER=nativeDockerContainerNetworkFilters` passed in 1.748 s on Apple Container 1.6.0. It created one disposable DockAir network and three cached-Alpine 3.22 records with `--pull=never`, one CPU and 256 MiB: default bridge, `none` and the custom network. Creating the custom-network record also prepares that network's CoreDNS helper; no workload VM was started (every record stayed `stopped` with no observed start). Apple reported the custom record's configured network with no live attachments, while CLI checks selected it by name, full ID and short ID, rejected a name prefix, an uppercase variant and `default`, selected `bridge`/`dockair-default` and `none`, and covered OR, the running-only default, status-implied all and a positive limit. The records, network and helper were removed; native containers returned to one stopped container and networks to `default` only. The full native matrix was not rerun.

## Exact container-list volume/mount filtering

**Implemented:** `docker ps --filter volume=VALUE` now matches exact exposed mount identities: nonempty volume name in preference to source, bind source when no exposed name exists, and nonempty container destination. The helper reads persisted `ResolvedMount` values, consistent with their list/inspect projection; it does not resolve names through the volume store or access host paths. A named volume's private directory/disk-image source is not a name alias. Bind paths use the already-resolved source stored at creation, not a freshly canonicalized filter. Repeated values are ORed and other filter groups are ANDed; empty/inactive groups do not restrict selection. Invalid value shapes fail before native reads. The filter does not imply `all`, and applies before limit truncation and optional size scans. Missing-native metadata can still match. Semantics were checked against [Moby 26.1.0 volume filtering](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go), which builds lookup keys from mount Name-or-Source and Destination; no live Moby daemon comparison was performed.

**Verification:** the focused mount/state/list/bounds set passed 29 tests in 0.216 s. Six new enabled tests cover exact name/source/destination matches, named versus bind projection, anonymous and ext4-backed mount metadata, rejected prefixes/case variants/regex-like strings/private backing paths, boolean sets and multiple-value OR, empty groups, malformed shapes before native reads, ordinary/implicit-all/positive-limit state selection, API 1.41/1.45, missing-native records, bounds/label/limit/size composition and real Docker CLI output. Static snapshots are published in one metadata update rather than repeatedly creating/persisting irrelevant fixture workloads. `make check` passed 39 JavaScript tests, strict formatting and 337 declared Swift tests (303 passed, 34 opt-in skips; 6.059 s for Swift).

**Native verification:** `DOCKAIR_TEST_CONTAINER_MOUNT_FILTERS=1 make test FILTER=nativeDockerContainerMountFilters` passed in 0.455 s on Apple Container 1.6.0. It created two disposable cached-Alpine 3.22 records with `--pull=never`, network `none`, one CPU and 256 MiB configuration, but started neither VM. One record had a private named host-shared volume and a read-only bind directory containing a space in its path; the other had no mounts. CLI checks covered volume name, canonical bind source, both destinations, nonmatching private volume source/path aliases/prefixes, default running-only behavior, status-implied all and positive limits. Both records and the named volume were removed; the bind directory remained intact until temporary-fixture cleanup. Native counts returned to one stopped container, zero running containers and twelve images. No shared images or existing workloads were modified. Ext4/anonymous filtering has fixture coverage here, not a new native lifecycle certification; the full native matrix was not rerun.

## Container status and observed exit-code filters

**Summary and root cause:** `docker ps --filter status=created` omitted created records unless `--all` or a positive limit was also supplied. `Gateway.listContainers` applied its running/restarting-only guard before matching `status`, without recognizing that an active status filter must imply `all`. Unknown status values silently returned an empty success response, and `exited` was absent from the filter allowlist (`501`). Fixture regressions reproduced all three: the exact same created records appeared with `all=1`, ruling out bad state projection or filter decoding. Existing list tests did not exercise standalone stopped-status selection. LLDB resolved the guard breakpoint, but macOS denied attaching; no permissions were changed, and source tracing plus the `all` differential established the fail path.

**Fix:** `ContainerStateFilter` validates the seven Docker status strings and signed-integer exit codes before native reads. Active status values include non-running records; empty/inactive groups do not. Exit codes alone do not imply `all`, but can compose with status, positive limits, bounds and other filters. Multiple values within a group are ORed and groups are ANDed. Matching uses persisted exit observations, a nonempty observed start, projected exited/dead state, and matching native ownership/start when present. It never treats inspect's unknown `-1` as an observed result. The existing projection preserves confirmed exits during VM teardown and keeps pending restarts out of exit-code matches; a missing native resource can retain its last observed code. Valid paused/removing queries yield no matches rather than implying those lifecycle features exist.

Semantics were checked against [Moby 26.1.0 list filtering](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go) and its [state validation](https://raw.githubusercontent.com/moby/moby/v26.1.0/container/state.go). No live Moby daemon comparison was performed.

**Validation and experiment ledger:** the initial two regression tests failed with three issues; the `all=1` and ordinary-list controls passed. After the policy change, the 23-test focused list/bounds/state run exposed only a CLI fixture problem: server startup reconciliation cleared an unsupported synthetic restart flag and the default fixture process immediately exited zero. Capturing the actual names confirmed the extra `restarting` and `running` rows. Holding the live fixture process and modeling pending restart during native teardown stabilized that fixture; all 23 focused tests then passed in 0.506 s. Eight new enabled tests cover the original regressions, signed/overflowing inputs, inactive/boolean sets, multiple-value logic, API 1.41/1.45, stale/foreign/missing-native records, unknown codes, never-started and restarting exclusions, confirmed exits before teardown, bounds/limit/size composition and real Docker CLI results/errors.

The first two full runs passed all feature tests but hit the unchanged one-second `subprocessOutputArrivesBeforeProcessExit` deadline. That test passed three isolated runs (0.008/0.017/0.007 s), and the full gate passed with only the new enabled state-filter tests excluded. The new fixtures were doing repeated create-and-fsync work unrelated to list selection. Replacing that setup with one batched metadata snapshot retained the assertions and reduced contention: two consecutive complete `make check` runs passed 39 JavaScript tests, strict formatting and 330 declared Swift tests (297 passed, 33 opt-in skips; 5.911/6.075 s). No subprocess implementation or timeout was changed; this is not a general certification of deadline-test stability under arbitrary host load.

**Native verification:** `DOCKAIR_TEST_CONTAINER_STATE_FILTERS=1 make test FILTER=nativeDockerContainerStateFilters` passed in 0.958 s on Apple Container 1.6.0. It ran cached Alpine 3.22 with `exit 7`, `--pull=never`, network `none`, one CPU and 256 MiB, plus one never-started control. It verified persisted exit 7, native teardown, standalone created/exited status filters, exit filtering with and without `--all`, combined status/exit filtering, positive-limit selection and that a never-started record does not match exit zero. Both records were removed; counts returned to one stopped container, zero running containers and twelve images. The full native matrix was not rerun.

## Exclusive container-list before/since bounds

**Implemented:** `before`/`since` filters and legacy query aliases in container listing. Both anchors and the ordered candidates resolve from one immutable Store snapshot, using the existing name/full-ID/unique-prefix resolver now shared through `Snapshot.container`. Boundaries exclude their anchors and run before other filters, limit truncation and size measurement. Anchors may be stopped, filtered out or missing natively, but must exist in managed metadata. Relative bounds do not imply `all`. Array/boolean-set filter encodings, inactive values, query/filter aliases and duplicate aliases for one record are supported. Missing anchors return `404`, ambiguous references `409`, and empty filter references, duplicate query options or competing anchors per direction `400`, before native reads. Empty legacy queries and empty/inactive filter groups are no-ops. Equal/crossed combined bounds produce an empty intersection in the existing deterministic creation/tie order.

The implementation was compared with [Moby 26.1.0 list filtering](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go). Moby walks its sorted records for exclusive boundaries but overwrites an anchor while iterating multiple map values and processes `before` before `since`; DockAir deliberately rejects competing anchors and uses an explicit intersection rather than copying order-dependent or crossed-bound behavior. Legacy query fields are explicitly mapped to this filter contract. No live Moby engine comparison was performed.

**Verification:** the focused bounds/list set passed 15 tests (0.677 s). Eight added tests cover names/slashes/full IDs/prefixes, API 1.41/1.45 query aliases, exclusive bounds, intersections, filter/limit/size composition, equivalent aliases and boolean-set encoding, early request failures, missing-native anchors, timestamp ties and ambiguous prefixes, immutable snapshot resolution after live metadata changes, and real Docker CLI filters/error output. The extended `nativeDockerContainerList` passed in 0.503 s on Apple Container 1.6.0 using three disposable cached-Alpine records, no VM starts or pulls, and verified before/since by name and ID prefix, combined/equal bounds, ordinary filter composition and the legacy query path. All records were removed; native counts returned to one stopped container, zero running containers and twelve images.

The first full check stopped at a test-file line-length error introduced by the final versioned-route assertion edit. Formatting that file resolved it; the rerun passed 39 JavaScript tests, strict Swift formatting and 321 declared Swift tests (289 passed, 32 opt-in skips; 6.056 s for Swift). The full native matrix was not rerun.

## Container-list recency and limits

**Implemented:** newest-first `GET /containers/json`, with `limit` used by `docker ps --latest` and `--last N`. Positive limits include non-running records and count only records matching the existing filters; truncation happens before size measurement. Absent/empty/zero/negative limits preserve the unbounded ordinary running/restarting-only view unless `all` is requested. Malformed/overflowing/duplicate limits fail with `400` before native reads. Nonempty legacy `before`/`since` queries now return `501` rather than being silently ignored; their filter keys remain unsupported. New container records use millisecond ISO-8601 creation times without a schema change. Ordering parses timestamps once with the existing exact seconds/nanoseconds parser; timezone offsets are respected, ties use ascending IDs and unknown dates sort last. Old whole-second timestamps are not rewritten and their lost subsecond order is not reconstructed.

Semantics were checked against [Moby 26.1.0 container listing](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/list.go) (`Limit > 0` bypasses the stopped exclusion and bounds included rows) and [Docker CLI 29.9.2 list options](https://raw.githubusercontent.com/docker/cli/v29.9.2/cli/command/container/list.go) (`--latest` sets the limit to one).

**Verification:** the focused list/prune set passed 23 tests in 0.415 s, including the timestamp-sensitive prune cases. Seven new enabled tests cover exact nanosecond/timezone ordering and legacy ties, limit parsing and overflow, stopped-record participation, filter-before-limit and limit-before-size behavior, early validation, fractional creation metadata and real Docker CLI latest/last output. `make check` passed 39 JavaScript tests, strict Swift formatting and 313 declared Swift tests (281 passed, 32 opt-in skips; 6.719 s for Swift).

**Native verification:** `DOCKAIR_TEST_CONTAINER_LIST=1 make test FILTER=nativeDockerContainerList` passed in 0.428 s on Apple Container 1.6.0. The test created three disposable records from cached Alpine 3.22 with `--pull=never` and network `none`, without starting their VMs. It verified ordinary/`--all` views, newest-first order, `--latest`, `--last 2`, filtered `--last 1` and fractional timestamps, then removed all three records. Native counts returned to one stopped container, no running containers and twelve images. The shared builder and other resources were untouched; the full native matrix was not rerun.

## Optional container list/inspect sizes

**Implemented:** `size` on container list and inspect, exposed by `docker ps --size` and `docker inspect --size`, reusing Apple's existing `ContainerRuntime.containerDiskUsage` primitive. `ContainerSize.swift` shares the ownership check and accounting with `GET /system/df`; it reports the whole allocated native bundle (root disk and logs) in both `SizeRw` and `SizeRootFs`, not a separate writable diff or exclusive APFS clone usage. Missing/replaced native containers and failed measurements retain system df's zero compatibility value. Omitted/false size requests omit both fields and do not measure. List filters run before measurement. The parser follows [Moby 26.1.0 `BoolValue`](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/httputils/form.go), used by its [container-list route](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/container/container_routes.go); duplicate size options are deliberately rejected. Cancellation drains a pending native measurement before stopping the batch.

**Local verification:** the 12-test focused container-size/system-df set passed (0.166 s). Eight new size tests cover boolean spellings, absent fields/no size scans by default, list/inspect/df agreement, name/full-ID/short-ID lookup, selected/visible-only measurement, missing/replaced ownership, measurement failure, duplicate-query validation, cancellation before a second measurement, and real Docker CLI inspect/ps output. `make check` then passed 39 JavaScript tests, strict Swift formatting and 305 declared Swift tests (274 passed, 31 opt-in skips; 5.913 s for Swift).

**Native verification:** `DOCKAIR_TEST_CONTAINER_SIZE=1 make test FILTER=nativeDockerContainerSize` passed on Apple Container 1.6.0 (0.803 s). It used already-cached Alpine 3.22 with `--pull=never`, network `none`, one CPU and 256 MiB, wrote a small marker, waited for exit/native teardown and compared both inspect/list fields and system-df size against a positive `NativeRuntime.containerDiskUsage` measurement. The real CLI also displayed `ps --size`. The test removed its container; native resource counts returned to the baseline of one stopped container, no running containers and twelve images. The shared builder and other native resources were untouched. This opt-in test is separate from the full native matrix, which was not rerun.

## OCI image history

**Implemented:** `GET /images/{name}/history` / `docker image history` over the cached image's raw OCI history. Newest-first rows retain build commands, comments and Unix timestamps; metadata-only entries have size zero and do not consume manifest layers. The newest row receives the native image ID and current tags sharing that digest; earlier rows keep `<missing>` IDs and null tags. No parent lineage is invented. `NativeRuntime.image` now carries each variant's manifest layer descriptors alongside its raw config. **Sizes are manifest blob bytes (usually compressed), not filesystem diff/snapshot usage.** The default variant remains `linux/arm64`, as in image inspection, with no newer-API platform selection. Request bodies/options and malformed metadata fail explicitly. No pull, image mutation or container lifecycle work is performed.

The response semantics were compared with [Moby 26.1.0 classic history](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/image_history.go) and its [containerd history implementation](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/containerd/image_history.go). Both use layer filesystem/snapshot sizes, which Apple does not expose per layer; DockAir documents its blob-size difference rather than presenting those values as equivalent.

**Verification:** `make check` passed 39 JavaScript tests, strict Swift formatting and 296 declared Swift tests (266 passed, 30 opt-in skips). Eight enabled history tests cover reversed ordering and nonempty-layer alignment, lossless command whitespace, absent history/timestamps, malformed metadata, versioned/encoded routes, same-ID tag merging, request validation, missing/ambiguous IDs and real Docker CLI formatting/quiet output. Native read-only history passed with cached Alpine 3.22 (0.587 s), then multi-layer Python 3.12 Alpine (0.891 s). Each native run verifies tag and full-ID lookup, build commands/comments, layer-size totals and failure on a missing image. The native image-save smoke passed concurrently with the Python history check (0.465 s). No images or containers were modified. The full native matrix was not rerun.

```sh
# The service must already be running and the selected image cached.
DOCKAIR_TEST_HISTORY_IMAGE=python:3.12-alpine make test FILTER=nativeDockerImageHistory
```

**CLI formatting regression found during verification:** the initial fixture and native Alpine runs passed, but native Python failed the `CreatedBy` equality assertion for both tag and ID selectors (0.604 s). A repeated differential run (0.957 s) confirmed raw API commands exactly matched the OCI config and CLI commands matched after tab replacement; only the original exact CLI/raw comparison failed. The cause was a test assumption, not gateway corruption: Docker CLI 29.9.2's [`historyContext.CreatedBy`](https://raw.githubusercontent.com/docker/cli/v29.9.2/cli/command/image/formatter_history.go) replaces tabs with spaces even with `--no-trunc` and `{{json .}}`. The initial workloads lacked tabbed commands. The test now separately asserts raw preservation and CLI normalization; `imageHistoryPreservesCommandWhitespace` and a tabbed fixture in `imageHistoryDockerClient` prevent regression without normalizing production API text. The original Python workload and the full local suite passed after that test-only correction.

## OCI-layout image save

**Implemented:** `GET /images/get?names=...`, `GET /images/{name}/get` and `docker image save` through Apple's `ClientImage.save`, with private archive staging, streamed response ownership and cleanup. Selection covers normalized tags, exact stored digest-qualified references, IDs/prefixes, repository expansion and deduplication. Validation rejects empty/malformed/oversized selectors, request bodies, unsupported options and platform selection. Repository-qualified digest requests do not substitute other repositories' tags. The output is an OCI-layout tar, not a legacy Docker archive; historical tag reconstruction, legacy-engine loading and multiplatform round trips are not certified.

**Verified locally:** `make check` passed: 39 JavaScript tests, strict Swift formatting and 287 declared Swift tests (258 passed, 29 skipped). Seven enabled save tests cover selector resolution and repository prefix traps, bounded reference grammar, validation before native save, exact streamed bytes, abandoned-response cleanup, partial native-failure cleanup and the real Docker CLI against a private fixture-backed HTTP server. The new JavaScript fixture also passed an explicit `node --check`; `git diff --check` passed. Fixture archives verify transport only, not native OCI generation.

**Native verification passed:** The initial read-only `container image inspect alpine:3.22` preflight returned `XPC connection error: Connection invalid`. On continuation, `container system status` confirmed that the API server was stopped and not registered with launchd. `container system start --disable-kernel-install --timeout 30` started Apple Container 1.6.0 without a kernel download or service restart, and Alpine 3.22 was already cached. The real Docker CLI / native adapter smoke test passed for `alpine:3.22` (0.453 s), bare repository `alpine` (0.422 s), its full `sha256:` image ID (0.457 s) and its 12-character ID prefix (0.480 s). Each run checked `oci-layout` version 1.0.0, a nonempty `index.json` manifest list and private staging cleanup. No images were pulled, loaded, tagged or deleted, and no containers were created or started. The native service was left running.

`nativeDockerImageSave` is an opt-in read-only smoke test that saves an explicitly selected cached image through the real Docker CLI, reads `oci-layout` and `index.json` from the resulting tar and checks staging cleanup. With the service already running and the image already cached:

```sh
DOCKAIR_TEST_SAVE_IMAGE=alpine:3.22 make test FILTER=nativeDockerImageSave
```

This test neither pulls nor loads images, creates containers nor changes tags. It is separate from `DOCKAIR_TEST_RUNTIME`; the previously certified 31-case native matrix below was not rerun for this change.

## Fully enabled native matrix on Apple Container 1.6.0 (2026-10-22)

`DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_DEVCONTAINERS=1 DOCKAIR_TEST_TESTCONTAINERS=1 make test-native` enables the build, Dev Containers and Testcontainers groups that the earlier 1.6.0 run skipped. The first attempt ran with the shared builder stopped; the BuildKit session test then failed with its documented "builder is not running" error and the Compose/Dev Containers build workflows fell back to Buildx's unsupported `docker-container` driver (privileged container rejected). With `container builder start`, all of `nativeBuildKitSessions`, `nativeComposeDevelopment`, `nativeDevContainersBuild`, `nativeDevContainersCompose`, `nativeDevContainersRegistry`, `nativeDevContainersUIDImageStore`, `nativeTestcontainersNode`, `nativeMultipleNetworksAndCompose` and `nativeSupervisionAndCompose` passed, alongside the 19 tests that passed in the first attempt. Under that full concurrency, `nativeServiceDNSAndCompose` hit its test deadline and `nativeDockerCLI` received `native VM teardown is still in progress; retry removal` from `docker rm` immediately after an exit; both passed when run alone (58.0 s and 9.9 s). Two changes followed: removal now waits up to fifteen seconds for native teardown instead of five, and the DNS/Compose tests treat a single `docker exec` attempt exceeding its 8-second limit as a failed attempt to retry rather than aborting the test. The repeated fully enabled concurrent matrix then passed **all 31 native tests in 110.609 s** on Apple Container 1.6.0 with the stock guest. The 15-minute IDE soak remains not re-run.

## System disk usage (2026-10-22)

**Implemented:** `GET /system/df` / `docker system df` (and `-v`) in the legacy shape (`LayersSize`, `Images`, `Containers`, `Volumes`, `BuildCache`) that Moby 26.1.0 returns and that the Docker CLI 29.9.2 converts for API versions before 1.52 into its TOTAL, ACTIVE, SIZE and RECLAIMABLE columns. `type` (repeatable `container`, `image`, `volume`, `build-cache`) is honored from API 1.42; API 1.41 always returns every kind; unknown types and other query options return `400`; `verbose` is accepted with no effect on the legacy shape. The route does not take the mutation gate. Images are one entry per image ID with merged `RepoTags` and `RepoDigests`; sizes come from Apple's `ClientImage.calculateDiskUsage`, which counts allocated content blobs and unpacked per-image snapshots, so they are on-disk bytes and larger than Docker's compressed layer sizes. `LayersSize` is Apple's total allocated store, including orphaned content. `Size` is the footprint of an image ID (bytes still referenced if only it is active) and `SharedSize` is `Size` minus the bytes only it holds, derived from two store scans per image ID plus one baseline (2N+1 XPC calls for N image IDs; about 3 s for 24 IDs and 60 references on the development host). `Containers` counts native containers of any owner using the digest or a reference. The CLI's image RECLAIMABLE therefore excludes orphaned blobs that Apple's own `container system df` includes (observed 43.27 GB against 43.46 GB of 43.85 GB). Containers are DockAir-managed records with `SizeRw` and `SizeRootFs` set to the allocated bytes of Apple's container bundle through `ContainerClient.diskUsage` (an upper bound on Docker's writable layer with APFS clones; missing or unowned natives report 0). Volumes carry `UsageData.Size` from the allocated bytes of the backing sparse ext4 image or directory and `RefCount` from DockAir container records in any state. `BuildCache` is always empty because Apple's builder keeps its cache inside the builder VM without an API. New `ContainerRuntime` primitives: `imageDiskUsage(activeReferences:)` and `containerDiskUsage(_:)`.

Behavior was checked against [Moby 26.1.0 `getDiskUsage`](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/system/system_routes.go), the [Docker CLI 29.9.2 vendored client's legacy conversion](https://raw.githubusercontent.com/docker/cli/v29.9.2/vendor/github.com/moby/moby/client/system_disk_usage.go) and Apple container 1.6.0's [`ImagesService`](https://raw.githubusercontent.com/apple/container/1.6.0/Sources/Services/ContainerImagesService/Server/ImagesService.swift), not executed against a live Moby engine. A read-only native check on Apple Container 1.6.0 compared `docker system df` through a gateway with Apple's `container system df`: the image total matched (43.85 GB, one active image).

### Short regression evidence

- `DiskUsageTests.swift` covers, with fixture runtimes: images sharing a base blob (footprint, shared size, merged repository tags for one image ID, a container-using image, the CLI's reclaimable formula over the result, `LayersSize` including orphaned bytes, and exactly one baseline plus two scans per image ID); container `SizeRw` and `SizeRootFs` from the native bundle, the container name, and volume `RefCount` for a bind-mounted named volume and an unreferenced one plus a nonzero size for an anonymous ext4 volume; `type` selection returning only the requested kinds, `verbose` accepted, an empty `BuildCache`, API 1.41 returning every kind despite `type`, and `400` for an unknown type and for another query option.
- `DiskUsageClientTests.swift` with `scripts/tests/fixtures/disk-usage-client.mjs` is a real Docker CLI client regression backed only by offline fixtures.
- Run the focused tests with `make test FILTER=DiskUsage`; `make check` runs the full gate.
- Execution used fixture runtimes. The image figures from a live store come only from the read-only comparison above; the native suite has no disk-usage test, and no live container or volume sizing was compared with Docker.

## Apple Container 1.6.0 upgrade (DockAir 0.20.0) (2026-10-22)

**Changed:** DockAir 0.20.0 targets Apple Container 1.6.x only (signed release 1.6.0, commit `ca4884f`). Swift packages are pinned to apple/container 1.6.0 and apple/containerization 0.52.1; the builder shim is 0.13.2. The runtime guard now rejects 1.3.x. This is breaking: install Apple Container 1.6.0 (`container system stop`, install the signed package from <https://github.com/apple/container/releases/tag/1.6.0>, `container system start`). DockAir 0.19.0 remains the 1.3.x release. Docker side unchanged: API 1.41-1.45, Docker CLI 29.9.2 verified.

**Pinned defaults for Swift-package consumers:** init image `ghcr.io/apple/containerization/vminit:0.52.1` and builder `ghcr.io/apple/container-builder-shim/builder:0.13.2`. The builder default previously resolved to tag `0.0.0`, because Apple's release build flags are absent for package consumers.

**Workarounds checked against 1.6.0 sources:** retained, XPC stdio descriptor transfer copies and the string-encoded `KILL` signal for exec processes (`ClientProcess.kill` still encodes an integer). The explicit `useInit` assignment is now redundant but harmless; it is fixed upstream in 1.6.0.

**Duplex exec deadlock:** [containerization#933](https://github.com/apple/containerization/pull/933) (in 0.47.0 and later) fixes the shared `vminitd` I/O stall. On the stock 1.6.0 guest, `examples/devcontainers/verify-exec-stream.mjs` passed: default mode 5/5 exact 5 MiB round trips through DockAir; `--stress` 24 rounds through DockAir and `--native --stress` 24 rounds directly through Apple, all exact, with no stalls or timeouts. The 0.42.0 patch tooling (`scripts/build-guest-init.mjs`, `scripts/guest-init/`, `scripts/patches/containerization-0.42.0-io-backpressure.patch`) was therefore removed. `DOCKAIR_INIT_IMAGE` still selects any init image for new guests.

**Native suite:** `make test-native` (31 Swift Testing tests, including the new `nativeImagePrune`, `nativeDockerStatsAndExport` and `nativeDockerCommitRoundTrip`) passed in 85 s on Apple Container 1.6.0 with the stock guest, after two fixes it found (see the two 2026-10-22 entries below): digest-only image names reported in `RepoDigests`, and export/commit retried through Apple's stopped path.

**Security fixes gained since 1.3.1:** GHSA-4587-w9mm-xxvh and GHSA-rgqp-277h-gcwj (1.4.1); GHSA-vgrw-36j7-r93w and GHSA-fqxg-rrf3-358v (1.6.0).

**Not re-run on 1.6.0:** the 15-minute IDE API soak and the 28-case concurrent Dev Containers matrix. Earlier Dev Containers, Compose, BuildKit and Testcontainers evidence below was recorded on Apple Container 1.3.1 (patched 0.42.0 guest where noted).

**Builds on 1.6.0:** the native suite has no build test, so builds were smoke-tested separately through a gateway built from this branch: classic `DOCKER_BUILDKIT=0 docker build` with and without `-q`, and `docker buildx build --load` with the Docker driver (Buildx 0.38.1), each producing a runnable image. Apple's build moved to a CLI plugin in 1.6.0, and `container build --quiet` never exits ([apple/container#2387](https://github.com/apple/container/issues/2387), open); DockAir therefore no longer passes `--quiet` and withholds the progress stream itself for `q=1` (`quietClassicBuildsNeverPassQuietToApple`). The dedicated Buildx and Dev Containers build matrices were not re-run.

## Export retry after a just-exited guest (2026-10-22)

**Fixed:** on Apple Container 1.6.0, the full native suite showed `docker commit` immediately after a foreground `docker run` failing with `cannot snapshot disk: container is not running`. Apple still reported the container as running, chose its snapshot export path, and the guest had already exited. Export and commit now retry once through Apple's stopped path when the first attempt began from a running state and Apple records the stop within five seconds; a container already stopped at the first attempt is not retried. `exportRetriesThroughTheStoppedPathWhenTheGuestExitsMidSnapshot` in `StatsExportTests.swift` covers both branches.

## Docker-shaped image references (2026-10-22)

**Fixed:** image list and inspect reported every native store name in `RepoTags`, including digest-only references such as `redis@sha256:...`, Apple's stock `vminit@sha256:...` and untagged commits. Docker CLI 29.9.2 silently omits images whose `RepoTags` hold a digest reference, so these images were invisible in `docker images`, including with `--filter dangling=true`, although the API returned them. Names are now split like Docker: tagged names in `RepoTags`, digest references (repository plus digest) in `RepoDigests`, and ID-only names in neither. Found by `NativeCommitTests.swift` on Apple Container 1.6.0; `imageReferencesSplitTagsFromDigestsLikeDocker` in `CoreTests.swift` covers the mapping, and the image prune client fixture now matches images by tag, digest reference or ID.

## Container commit (2026-10-21)

Historical initial acceptance record; bounded ONBUILD support was added in the 2026-11-14 entry above.

**Implemented:** `POST /commit` / `docker commit`, modeled on Moby 26.1.0's commit merge and `BuildFromConfig` and on Apple container 1.6.0's own `container commit`, which DockAir re-implements on its pinned client. Query keys are `container` (required), `repo`, `tag` (default `latest`, ignored without `repo`), `comment`, `author`, `pause` and repeatable `changes`; other keys and repeated single-value keys return `400`, and the optional `ContainerConfig` body (or `null`) rejects meaningful unknown keys with `501`. The image is one squashed uncompressed layer from Apple's ext4 root filesystem export (mounts, volumes and tmpfs excluded), not parent layers plus a diff, so it shares nothing with the base image; history has one entry. The configuration merges the container's create configuration over the source image configuration with Moby's rules, then the body and `--change` instructions; Docker's Entrypoint/Cmd split is preserved, unlike Apple's `container commit`. Supported changes are `CMD`, `ENTRYPOINT`, `ENV`, `LABEL`, `EXPOSE`, `VOLUME`, `WORKDIR`, `USER` and `STOPSIGNAL`; `ONBUILD` and `HEALTHCHECK` return `501` and other instructions `400`. `pause` has no effect because Apple has no pause primitive, so running containers are disk-snapshotted and the image is crash-consistent, not quiesced. Untagged commits are stored as `dockair.invalid/committed@<manifest digest>` so they are dangling; the `201` response carries the native index digest as `Id`, and a `container commit` event is emitted. Commit runs under the mutation gate and stages the export plus the layout archive under the DockAir data directory (about twice the root filesystem), removing the workspace afterwards. `ContainerRuntime.normalizeImageReference` exposes Apple's store key for the requested repository and tag.

Behavior was checked against [Moby 26.1.0 `daemon/commit.go`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/commit.go), its [Dockerfile `BuildFromConfig`](https://raw.githubusercontent.com/moby/moby/v26.1.0/builder/dockerfile/builder.go) and Apple container 1.6.0's [`OCIImageArchive`](https://raw.githubusercontent.com/apple/container/1.6.0/Sources/ContainerCommands/Image/OCIImageArchive.swift) sources, not executed against a live Moby engine.

**Query decoding fix:** the Docker CLI regression showed that `+` in query strings (Go's form encoding for spaces) reached handlers literally, so `--change 'CMD ["serve"]'`, `-m "two words"` and any other spaced query value were corrupted. Requests now decode `+` as a space before percent-decoding, matching Go's `url.ParseQuery`; a literal plus still arrives as `%2B`. `queryDecodesFormEncodedSpacesLikeGo` in `CoreTests.swift` covers it.

### Short regression evidence

- `CommitTests.swift` covers Moby's merge rules (environment override and append, inherited `Cmd`, `WorkingDir`, `User` and `StopSignal`, unioned labels and ports, a user entrypoint keeping the user's command, and an explicit empty entrypoint inheriting `Cmd`); the Dockerfile change subset including shell and JSON forms, quoted and legacy `ENV`/`LABEL`, `EXPOSE`, `VOLUME`, relative `WORKDIR`, multi-line changes and the `ENTRYPOINT` clearing of `Cmd`; rejection of `RUN`, `FROM`, `ONBUILD`, `HEALTHCHECK`, invalid ports and protocols, relative volumes, malformed `ENV` and unterminated quotes with `501` or `400`; and a commit of a running container with `pause`, `comment`, `author` and `changes` whose loaded OCI layout has one uncompressed layer with the exported bytes, a matching digest and diff ID, the repository annotations, the expected merged configuration and history comment, and a staging workspace that is deleted afterwards. A commit without `repo` is named `dockair.invalid/committed@<manifest digest>` and detected as dangling. Validation covers `400` for a missing container, unknown query keys, repeated `repo`, invalid repository and tag, non-object bodies and unsupported changes, `501` for unknown body fields, `404`, `409` for replaced ownership and a transitional state with no export recorded for any rejected request, and `502` for a native export failure and a native load failure.
- `CommitClientTests.swift` with `scripts/tests/fixtures/commit-client.mjs` is a real Docker CLI client regression backed only by offline fixtures.
- `NativeCommitTests.swift` (`nativeDockerCommitRoundTrip`) runs a real Docker CLI against a native gateway: commit a stopped Alpine container with `CMD` and `ENV` changes and a message, check that running the committed image prints the marker file and that `image inspect` shows the new environment variable, then commit without a repository and look for the dangling `dockair.invalid/committed` image. It requires `DOCKAIR_TEST_RUNTIME` and **has not been executed** in this session.
- Run the focused tests with `make test FILTER=Commit` and the native test with `make test-native FILTER=nativeDockerCommitRoundTrip`; `make check` runs the full gate.
- Execution used offline fixtures only. No real export, native image load, image prune of a committed image, VM/build workflow, service restart, remote CI or push was performed.

## Container stats and export (2026-10-21)

**Implemented:** `GET /containers/{id}/stats` / `docker stats` and `GET /containers/{id}/export` / `docker export`, backed by Apple's `ContainerClient.stats` and `export` through new `ContainerRuntime.stats` and `export` primitives. Stats parse `stream` (default true) and `one-shot` (default false) with Moby's boolean semantics, reject repeated values and `stream` with `one-shot` (`400`), prime `precpu_stats` for non-streaming requests by sampling twice about one second apart (`one-shot` samples once with empty `precpu_stats`), and stream newline-delimited frames every second until the client disconnects or the container record is removed. Non-running, missing-native and ownership-replaced containers return Moby's empty `StatsJSON`; non-streaming native failures return HTTP errors while streams degrade failed samples to empty frames. Apple's counters map to Docker fields (CPU microseconds to nanoseconds, memory usage/limit with empty `stats`, process count, block read/write, `eth0` network bytes), with a synthetic `system_cpu_usage` of monotonic uptime times guest vCPUs so Docker's CPU formula yields guest CPU time over wall time and 100% is one vCPU. Export accepts running or stopped owned containers (`409` otherwise or after an ownership change), has Apple flatten the ext4 root filesystem into a tar (running containers are disk-snapshotted first, so the archive is crash-consistent, not quiesced), stages it in a private workspace under the DockAir data directory so native failures return HTTP errors before streaming, deletes the workspace after the response and emits a `container export` event. Bind/volume mounts and tmpfs are not part of the archive. Neither route takes the mutation gate.

Behavior was checked against [Moby 26.1.0 `daemon/stats.go`](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/stats.go), its [container routes](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/container/container_routes.go) and Apple Container 1.3.1's [`ContainersService`](https://raw.githubusercontent.com/apple/container/1.3.1/Sources/Services/ContainerAPIService/Server/Containers/ContainersService.swift) and [Swift client](https://github.com/apple/container/tree/1.3.1/Sources/Services/ContainerAPIService/Client).

### Short regression evidence

- `StatsExportTests.swift` covers the Apple-sample to `StatsJSON` mapping (CPU nanoseconds, online CPUs, memory usage/limit, process count, network bytes, block read/write entries, and omitted networks with zero memory when Apple reports none) and the Docker CLI 29 CPU formula applied to two frames, giving 50% for half a second of guest CPU over one second on two vCPUs; non-streaming requests (API 1.45 path) waiting about a second and filling `precpu_stats`, while `stream=0&one-shot=1` samples once with empty `precpu_stats`; empty frames without native sampling for stopped containers and containers whose native ownership label was replaced; `400` for `stream` with `one-shot` and for repeated `stream`, `404` for a missing container and `502` for a native sampling failure; a real Unix-socket stream read with curl yielding at least two frames for the container, with `precpu_stats` filled after the first; export of running and stopped containers streaming the native archive bytes over the socket, calling the runtime once for that container and releasing the staging workspace afterwards; and export refusing replaced ownership and a transitional state (`409`), returning `502` for a native export error and a missing container (`404`), with no completed native export recorded for any rejected request.
- `StatsExportClientTests.swift` with `scripts/tests/fixtures/stats-export-client.mjs` is a real Docker CLI client regression against an explicit private Unix socket and private Docker configuration, backed only by offline fixtures.
- `NativeStatsExportTests.swift` (`nativeDockerStatsAndExport`) runs a real Docker CLI against a native gateway: a busy-loop Alpine container with `--cpus 1` and `--memory 256m` must report `docker stats --no-stream` CPU between 50% and 150%, nonzero memory usage and a nonzero process count, then `docker export -o` must produce a tar listing `etc/alpine-release` and the container's `marker` file. Native verification covers file presence only, not ownership or extended attributes. It requires `DOCKAIR_TEST_RUNTIME` and **has not been executed** (Apple container service not running in this session).
- Run the focused tests with `make test FILTER=StatsExport` and the native test with `make test-native FILTER=nativeDockerStatsAndExport`; `make check` runs the full gate.
- Execution used offline fixtures only. No real stats sampling, native export, VM/build workflow, service restart, remote CI or push was performed.

## Unused-image prune over Apple's shared store (2026-10-21)

**Implemented:** `POST /images/prune` / `docker image prune` removes unused images from Apple's shared image store, under the mutation gate, sequentially and not transactionally. Images are grouped by index digest (Docker image ID) and every reference of a selected digest is untagged in stable order; the response lists `{"Untagged": ref}` per reference then `{"Deleted": digest}`, with `image untag` and `image delete` events and no aggregate prune event. Default `dangling=true` selects digests whose references all lack a tag; `dangling` now includes digest-only references such as `redis@sha256:...`, matching Docker and Apple's `container image prune`, which also changes `docker images --filter dangling=true` output. `dangling=false` (`-a`) selects all unused images. `dangling` accepts only `1`, `true`, `0` and `false`; conflicting, other or empty values return `400`. Digests or references used by any native container (running or stopped, including Apple CLI containers, DockAir helpers and the builder) are never selected, and one used reference keeps all references of that digest. The configured init and builder images, including DockAir's `DOCKAIR_INIT_IMAGE` patched init, and any tag under `ghcr.io/apple/containerization/vminit` or `ghcr.io/apple/container-builder-shim/builder` are protected; Apple's own `container image prune -a` does not protect them. `until` compares the image configuration `created` time (not store or pull time) with the container prune parser, retaining images without `created`; `label`/`label!` match image configuration labels. Other filters such as `reference` return `501`; bodies, other query parameters and invalid values return `400`, all before any effect. After untagging, Apple's store-wide orphan collection (content and unpacked snapshots, serialized with pull/load commits by Apple's store lock) reports `SpaceReclaimed`, which is store-wide and so also covers content orphaned earlier by `docker rmi` or Apple CLI deletions and can be nonzero with no deleted images. Failures stop with `image prune stopped after N completed untags: ...` after a best-effort collection and without rollback. With image prune, all four prune endpoints exist and `docker system prune` can complete its container, network and image steps (volumes only with `--volumes`); build-cache prune is not implemented (`POST /build/prune` returns `501`). Against a request-logging mock, Docker CLI 29.9.2 called container, network, image (`dangling=true`) and build-cache prune in that order, ignored the `501` and exited 0. Behavior was checked against pinned [Moby 26.1.0 image prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/images/image_prune.go) and [Apple container 1.3.1 image prune](https://raw.githubusercontent.com/apple/container/1.3.1/Sources/ContainerCommands/Image/ImagePrune.swift) sources, not executed against a live Moby engine.

### Short regression evidence

- `ImagePruneTests.swift` covers default dangling selection (untagged and digest-only references selected, tagged images and a dangling image used by a native container retained) on unversioned, 1.41 and 1.45 paths, with untag/delete entries, per-digest events, reported `SpaceReclaimed` and idempotence; `dangling=false` spellings keeping images used by any native container (including a DockAir-created container and an image kept through one used tag of a shared digest) and configured or stock init and builder images; dangling mode keeping an image that also has a tag; `until` and label/negative-label vectors against image configuration `created` and labels, including the inclusive boundary and images without `created`; invalid and unsupported filters, extra query parameters and bodies rejected before any untag or collection; redundant `dangling` spellings accepted; stop-on-failure reporting with a best-effort collection of committed untags; reclamation of content orphaned by earlier removal with no deleted images; and the digest-only `imageIsDangling` change.
- `ImagePruneClientTests.swift` with `scripts/tests/fixtures/image-prune-client.mjs` is a real Docker CLI client regression against an explicit private Unix socket and private Docker configuration, backed only by offline fixtures.
- `NativeImagePruneTests.swift` exercises the native primitives only: it tags a unique reference of a pulled image, untags exactly that reference, runs the orphan collection and checks that the source image still resolves. It intentionally never runs a gateway prune against a real store, because that selects whole digests and could untag the user's images. It requires `DOCKAIR_TEST_RUNTIME` and was not executed in this session (Apple container service not running).
- Run the focused tests with `make test FILTER=ImagePrune` and the native primitives with `make test-native FILTER=nativeImagePrune`; `make check` runs the full gate.
- Execution used offline fixtures only. No real image pruning, native VM/build workflow, service restart, remote CI or push was performed.

## Unused-network prune and ownership-checked network removal (2026-10-21)

**Implemented:** `POST /networks/prune` / `docker network prune` removes DockAir-created custom networks, under the mutation gate and through the shared network removal path; the default bridge is never a candidate. Networks referenced by any DockAir container record (created, stopped or running) or attached to any native Apple container, including ones started outside DockAir, are retained; the network's own service DNS helper is excluded and removed with it. Moby prunes networks used only by stopped containers; DockAir retains them because Apple attaches networks at creation. Filters are `label`, `label!` and `until` with container prune semantics (inclusive persisted creation time; unknown or malformed times retained). Other filters return `501` and bodies/other query parameters/bad values `400`, all before deletion. The response is `{"NetworksDeleted": [names]}` in stable order, with no `SpaceReclaimed`. One `network destroy` event is emitted per network. Errors stop the batch (`network prune stopped after N completed removals: ...`) without restoring earlier removals. Hardening applies to `docker network rm` too: native deletion requires DockAir's `io.dockair.id` label, so a network replaced outside DockAir under the same name is left running while only the stale record and DNS helper are removed; previously any same-named native network was deleted. `network rm` now also returns `409` for an attached native container outside DockAir. Candidate scope, filters and response shape were checked against pinned [Moby 26.1.0 prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go), not executed against a live Moby engine. Only image prune remains unsupported; `docker system prune` can complete its container, network and volume steps before failing at the image step.

### Short regression evidence

- `NetworkPruneTests.swift` covers candidate selection with retention of networks referenced by a never-started container record and of networks with a native container started outside DockAir, plus `network rm` returning `409` for such an attachment; removal of the network's own DNS helper; label/negative-label/`until` vectors matching container prune; invalid and unsupported filters, bodies and extra query parameters rejected before deletion; stable name order; per-network events; stop-on-failure reporting; and ownership-checked removal when a native network was replaced outside DockAir, for both prune and `network rm`.
- `NetworkPruneClientTests.swift` with `scripts/tests/fixtures/network-prune-client.mjs` runs the real Docker CLI against an explicit private Unix socket and private Docker configuration, checking `docker network prune` label, negative-label and `until` filters with retained controls, rejection of the unsupported `dangling` filter and idempotence, backed only by offline fixtures.
- Run the focused tests with `make test FILTER=NetworkPrune`; `make check` runs the full gate.
- Execution used offline fixtures only. No real network pruning, native VM/build workflow, service restart, remote CI or push was performed.

## Unused-volume prune (2026-10-21)

**Implemented:** `POST /volumes/prune` / `docker volume prune` removes DockAir-brokered volumes not referenced by any container record, under the mutation gate and through the ordinary volume removal path. With API 1.42+ and unversioned paths (1.45) the default selects only volumes labeled `com.docker.volume.anonymous`; `all=true` includes named volumes. API 1.41 prunes every unused volume, with an explicit `all=false` rejected as a conflict, following Moby's implicit `all=true` for that version. New unnamed volumes, from container mounts or `POST /volumes/create`, now carry the label; earlier anonymous volumes lack it and are retained by default. Filters are `label`, `label!` and `all` (Go ParseBool spellings, conflicting values `400`); label semantics match container prune. Other filters return `501` and bodies/other query parameters `400`, all before deletion. `SpaceReclaimed` is measured as allocated backing bytes before removal, with unreadable entries counted as zero. One `volume destroy` event is emitted per volume. Errors stop the batch (`volume prune stopped after N completed removals: ...`) without restoring earlier removals. Image, network and system prune remain unsupported; `docker system prune` can partially complete before failing at an unsupported endpoint. Version handling, `all` validation and the anonymous label were checked against pinned [Moby 26.1.0 volume routes](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/volume/volume_routes.go) and [volume service](https://raw.githubusercontent.com/moby/moby/v26.1.0/volume/service/service.go), not executed against a live Moby engine. DockAir intentionally prunes its own `type=ext4` option volumes (Moby skips volumes with options), stops on the first removal failure and emits no aggregate `prune` event.

### Short regression evidence

- `VolumePruneTests.swift` covers the Moby label on container-created and unnamed API volumes; default anonymous-only selection on unversioned, 1.42 and 1.45 paths; `all` inclusion of named volumes; label/negative-label vectors matching container prune; invalid and unsupported filters rejected before deletion; the 1.41 implicit `all` conflict with an explicit `all=false`, extra query parameters and bodies; and retention of volumes referenced by stopped containers.
- `VolumePruneClientTests.swift` with `scripts/tests/fixtures/volume-prune-client.mjs` runs the real Docker CLI against an explicit private Unix socket and private Docker configuration, checking `docker volume prune` default, `--all` and label filter behavior with retained controls and idempotence, backed only by offline fixtures.
- Run the focused tests with `make test FILTER=VolumePrune`; `make check` runs the full gate.
- Execution used offline fixtures only. No real volume pruning, native VM/build workflow, service restart, remote CI or push was performed.

## Creation-age filters for container prune (2026-10-08)

**Implemented:** `POST /containers/prune` now accepts `until` alongside the existing label filters. It compares persisted creation time inclusively, not last exit/start time. Normal creation records currently store whole seconds; this feature does not reconstruct subsecond history. One cutoff is parsed before candidate selection or effects; relative durations are resolved once and floored to Unix seconds. Absolute timestamps retain separate integer seconds/nanoseconds, avoiding Double rounding at a destructive boundary. Bad or unsupported stored creation timestamps are retained when filtering by age.

The bounded parser accepts signed Go-style durations, nonnegative Unix timestamps and calendar dates in years 1970–9999. Zone-less calendar input uses the daemon's fixed offset at request time. Inputs are limited to 256 UTF-8 bytes, fractional components to nine digits, durations to Int64 nanoseconds and numeric timestamps to year 9999. Empty/inactive-only age groups, multiple distinct values and invalid dates fail with `400` before deletion; identical duplicate strings are de-duplicated. Negative durations and future dates are accepted deliberately. See `docs/COMPATIBILITY.md` for the exact supported subset. Parsing and creation-time semantics were checked against pinned [Moby 26.1.0 prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go) and [timestamp handling](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/time/timestamp.go), not executed against a live Moby engine.

### Short regression evidence

- **Eight new Swift test functions**, including parameterized vectors, cover duration composition/sign/units and overflow, zero handling, epoch/calendar fractions, leap/invalid dates, explicit offsets, fixed local offset versus historical DST, the year-9999 boundary, oversized input, distinct/duplicate/empty filters and malformed values before any deletion. A relative one-nanosecond duration at an exact second boundary must select the preceding second.
- Route fixtures prove deletion before and exactly at the cutoff, retention one nanosecond afterward, label conjunction, retention of malformed creation metadata, and independence from a deliberately future `finishedAt`. Boolean-set inactive values are tested, as is ordinary removal without an age filter afterward.
- The real Docker CLI fixture now runs **three cases**: `1h`, RFC3339 and Unix-second cutoffs. Each removes an old eligible target while preserving recent, protected-label and running controls, checks idempotence, and rejects unsupported `status` filters before effects. It uses explicit private Unix sockets/configuration, **Docker CLI 29.8.2** and **Node 26.2.0**, backed only by `FixtureRuntime`.
- Final `make check`, with all native opt-ins removed, passes **39 JavaScript tests** (13.892 s), Node-only syntax checks, strict Swift formatting and **201 enabled Swift tests / 226 total / 25 native skips** (2.390 s, excluding 32.58 s compilation). All 25 tracked JavaScript files were parsed; no TypeScript was added.
- `make build` passes in **73.49 s**, refreshing only repository-local `bin/dockair` (**0.19.0 / API 1.45**). Production code was unchanged by the final additional test vectors. `git diff --check` and all **135 local Markdown link targets** pass.
- Bounded Sol 6.1 and Luna 6 read-only reviews reported no actionable blocker. Those reviews were static inspection, not independent test runs or native validation.

The existing non-forcing removal path, lifecycle/ownership guards, volume retention, partial-success behavior and unmeasured `SpaceReclaimed: 0` are unchanged. No real container pruning, native build/VM workflow, service restart, remote CI, push or long-run soak was performed in this slice. The initial prune entry below is historical: its `until` rejection has now been superseded.

## Quiescent container prune and removal-result retry (2026-10-08)

**Implemented:** `POST /containers/prune` / `docker container prune` selects managed, quiescent created/stopped/missing-native records and delegates to the existing non-forcing deletion path under the mutation gate. Running/transitional/unknown native states, active exit observers, pending restarts and mismatched ownership are skipped. All volumes are retained. The response reports committed IDs and an unmeasured `SpaceReclaimed: 0`. Errors stop the batch without undoing prior removals; cancellation does not begin another item after current cleanup returns.

Filters are limited to `label` and `label!`, in existing array/boolean-set encodings. Unsupported filters, including `until`, are rejected before effects. Positive conditions are conjunctive; a negative group excludes the conjunction of its active conditions, with an empty group selecting nothing. This follows the label-group implementation in [Moby 26.1.0 prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go) and [MatchKVList](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/filters/parse.go), rather than the current CLI documentation's generic OR wording. This is an explicit API subset, not full prune equivalence. Image, volume and network pruning remain unsupported; a multi-endpoint `docker system prune` can complete its container step before failing elsewhere.

### Short regression evidence

- **14 new Swift test functions**, including parameterized route/filter/failure matrices and a real Docker CLI fixture, cover API 1.41–1.45/unversioned routing; idempotence; label existence/value and positive/negative groups; malformed/unsupported requests before deletion; created/exited/dead selection with running/transitional/pending/observer/foreign/untracked controls; named/anonymous volume retention; sequential partial failure and destroy events; failed-save retry and removed waiters; pending exec/scheduler cleanup; observed exit 17; and cancellation during a native-delete fixture that deliberately ignores cancellation until released.
- The first focused run exposed an incorrect test oracle: the fixture named `neither` still has `team=red`, so the key-only `label=team` condition must include it. Only that expected list was corrected; key/value matching logic was not weakened.
- `containerPruneDockerClient` uses **Docker CLI 29.8.2**, **Node 26.2.0**, an explicit private Unix socket and private Docker configuration. Unsupported mixed `until` filters preserve the candidate; CLI label/negative-label flags remove only the intended ID, retain controls and remain idempotent. Docker's `--force` bypasses its confirmation prompt; the fixture proves no native forced deletion occurs.
- Final `make check` passes **39 JavaScript tests** (13.838 s), Node syntax checks, strict Swift formatting and **193 enabled Swift tests / 218 total / 25 native skips** (2.388 s, excluding compilation). The new real-client fixture passes in **0.620 s**. All 25 tracked JavaScript files are parsed by the Node-only gate; no TypeScript source was introduced.
- `make build` passes in **75.27 s**, refreshing repository-local `bin/dockair` (**0.19.0 / API 1.45**) without installing or restarting a service. `git diff --check` and **135 local Markdown link targets** pass. No release or push was performed.
- An initial cold review identified the retry defect below. After its correction, a separate bounded read-only review found no remaining concrete blocker. These reviews are static evidence, not native validation.

### Removal-save retry RCA

**Symptom / root cause:** the shared deletion path successfully deleted a never-started native container, then a metadata save failed. It computed removal status only after that save, so a retry saw no native snapshot and lost the previously established zero status. The registered removed waiter stayed pending until retry, but then completed with an unknown code. Earlier assertions checked completion, not the status value.

**Reproduction:** strengthening `containerPruneFailedSaveRetainsMetadataAndWaiterUntilRetry` to require status zero failed with `waiter.removal.code == nil` before the fix. The fixture replaces `state.json` with a directory to force the real Store commit to fail after native deletion.

**Fix:** compute the known result before native deletion, retain it in `ExitObservations.pendingRemovalCodes` only after successful native deletion/already-absent handling, and notify removed waiters only after metadata commits. A retry uses the receipt only if the native resource is absent and no persisted/observed exit code is available. Any present native resource, a newly observed run, or completed retirement clears the temporary receipt.

**Validation / boundary:** the original failing assertion now passes. A replacement native run invalidates the old zero, an arbitrary missing-native record without a receipt remains unknown, an observed exit 17 is preserved, and new observation/retirement clear the receipt. It is in-memory, scoped to this gateway, and does not recover a result across a gateway restart or make native deletion and Store commit atomic. External native changes remain outside a cross-client transaction guarantee.

All execution in this slice used offline fixtures or repository-local builds. No real prune, native VM/build workflow, shared-builder change, service restart, remote CI or long-run soak was performed. Long-run work remains deferred.

## Digest-qualified native-local BuildKit inputs (2026-10-07)

**Implemented:** the Docker-driver image-source adapter now accepts native-local `repository@sha256:…` and `repository:tag@sha256:…` records when their explicit digest exactly equals the validated native root descriptor. It reuses the existing source-policy and read-only OCI reverse-session store. A digest-qualified record creates only the supplied pinned alias and canonical repository/digest alias, never a mutable tag or implicit `latest`. Mismatching index/manifest digests are skipped before descriptor authorization. Tagged aliases, native `buildReference` precedence, caller pull/custom-policy bypasses, nested frontend propagation, session limits and content bounds remain unchanged.

### Short regression evidence

- **Seven new Swift policy test functions** inspect actual emitted protobuf rules and regexes. They cover exact aliases, tag/digest deduplication in both orders, root binding, malformed references and descriptor limits, skipped-root nonauthorization, reference precedence, preservation of unknown fields, nested frontend behavior, caller bypasses, session collisions/isolation and revocation.
- The existing real HTTP/2 fixture matrix now runs **six modes × tagged/digest references = 12 cases**. It checks metadata discovery, exact ranged layer bytes, unauthorized/unknown content, bad ranges, and cleanup using `FixtureRuntime`; it does not run a native builder.
- **Baseline control:** at `71b4fbd`, the extended matrix failed all six new digest cases because Control.Solve contained no source-policy field (12); the tagged cases reported no issues. After the change, all 12 cases pass.
- Final `make check`, with native opt-ins removed, passes **39 JavaScript tests** (14.225 s), Node syntax checks, strict Swift formatting and **179 enabled Swift tests / 204 total / 25 native skips** (2.388 s, excluding compilation). The transport matrix passes in **0.690 s**. Runtime: **Node 26.2.0**; **24 JavaScript files**, no TypeScript source files.
- `make build` passes in **87.01 s**, refreshing only repository-local `bin/dockair`, still **0.19.0 / API 1.45**. `git diff --check` and **134 local Markdown link targets** pass. No release was published.
- A separate read-only review traced reference admission, policy rewriting, descriptor authorization and cleanup and found no actionable correctness finding. This was static review, not another test run.

No native Buildx validation of the new digest path, remote CI or long-run soak was performed. Existing native tagged-base evidence is not evidence for the added digest-only path. Bare image-ID sources and legacy builder-v2 REST builds remain outside this slice. The supplemental validation incident below prevents claiming that this entire work session left native services/cache untouched.

### Supplemental validation incident: wrong runtime executed scripts

**Summary / root cause:** an agent-side syntax-check loop used `process.execPath` inside a context tool whose JavaScript runner was Bun 1.4.2, incorrectly assuming it was Node. Bun accepted `--check` but executed the files. This was a validation-command error, not a DockAir feature-test failure. The repository entry points include real native workflows, so treating the runtime flag as a portable parse-only contract was unsafe.

**Observed effect and containment:** the loop reached `scripts/build-guest-init.mjs` and started `container build` for `dockair-vminit:0.42.0-io-0e5c9c706907` using a newly staged `.build/dockair-guest-init-OWU9kg` context. The tool timeout did not terminate its synchronous child process tree. The checker was paused before it could advance, its script/build children terminated, and the checker killed; subsequent process checks confirmed all three exited. No shared service or builder VM was stopped as cleanup.

**Audit boundary:** earlier entry points were reviewed without rerunning them. Most stop on missing workspace/mode/name/host arguments; the evidence module and standalone extension do not invoke their exported workflows. Compose-development and exec-stream can run without arguments and reach Docker CLI calls; the current default Docker context resolves to a nonexistent local Unix socket, and the tool environment had no Docker/DockAir overrides. This is corroborating state, not a captured transcript of those earlier calls or proof about every dependency import. Read-only native inspection showed the builder still running with its **2026-10-05T10:09:28Z** start identity, two CPUs and 2 GiB, and the inspected init-image creation metadata still dated October 5. Builder cache/download state was not audited or rolled back; it must be treated as potentially changed. The unintended attempt is **not** native validation of digest-local builds.

**Fix and validation:** `make check-syntax` now verifies genuine Node.js 26 before enumerating tracked `.js`/`.mjs`/`.cjs` files and invoking the selected Node binary's `--check`. It is a prerequisite of `make test-scripts`, hence also `make check`. A harmless console-only sentinel produced no execution output under Node's `--check` but printed under Bun, reproducing and distinguishing the failure. `make check-syntax NODE=/opt/homebrew/Cellar/bun/1.4.2/bin/bun` then failed with the runtime diagnostic **before** reaching file enumeration. The full gate was rerun successfully using explicit Node. This guard protects the repository gate; it does not make arbitrary external runtime commands safe. Future supplemental checks must select Node explicitly and bound child lifetimes rather than trusting the tool runner's executable or RPC cancellation.

## Existing-container restart-policy updates (2026-10-07)

**Implemented:** `POST /containers/{ref}/update` / `docker update --restart=…`, limited to restart policy. The handler uses the existing mutation gate, policy validator and atomic Store, requires an owned native resource, and never calls a native start/stop/recreate/resource-update operation. Empty policy names mean no-op. Successful changes preserve run identity, manual-stop state, retry count and backoff; only an already-pending retry can be canceled/reassessed. The handler saves before changing scheduler state or emitting `update`. It also prevents a delayed first reconciliation from treating the explicit update as a startup restart, without consuming other containers' startup policies.

The behavior was checked against [Moby 26.1.0 update handling](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/update.go), [container configuration updates](https://raw.githubusercontent.com/moby/moby/v26.1.0/container/container_unix.go), and the [restart manager](https://raw.githubusercontent.com/moby/moby/v26.1.0/restartmanager/restartmanager.go). This is a policy-only subset, not a claim of complete Docker update/resource compatibility.

### Short regression evidence

- **16 new Swift test functions** (including parameterized matrices and one Node-driven real Docker CLI/HTTP case) cover canonical policy/inspection/persistence; names, IDs and versioned routes; no-ops; malformed/unsupported inputs; meaningful pointer zero/false fields; AutoRemove; missing/replaced ownership; failed-save atomicity and no success event; pending-retry cancellation; eligible deadline/backoff/count preservation; later observed exits and retry limits; manual stops; first-reconciliation isolation; and policy recovery from a copied durable snapshot under a new Store lock.
- A real HTTP `wait` client receives streaming response headers while a retry is pending, then finishes with the known exit code after policy `no` cancels the retry. This proves release of an already-registered waiter, rather than issuing a new wait after the update.
- The Docker CLI check uses **Docker 29.8.2**, **Node 26.2.0**, a private Unix socket and **FixtureRuntime**. It exercises all four policy names, retry counts, inspection, unchanged native identity/memory, unsupported mixed updates and raw pointer-field requests. It does not use a native VM.
- `make check` passes: **39 JavaScript tests** (13.815 s), strict Swift formatting and **172 enabled Swift tests / 197 total / 25 native skips** (2.159 s, excluding compilation). The new CLI case passes in **0.654 s**.
- `make build` passes in **76.85 s**, refreshing only repository-local `bin/dockair` (still **0.19.0 / API 1.45**, no release published). All **24 JavaScript files** pass syntax checks; there are no TypeScript source files. `git diff --check` and **134 local Markdown file targets** pass.
- A separate bounded read-only review traced the handler through Store, exit observation, reconciliation and supervision and found no remaining actionable correctness issue. That review was static evidence, not an additional test run.

### Experiment ledger: CLI flag normalization

1. The new client test first failed against baseline `e89aa86` at the unsupported update route (HTTP 501). This establishes that it exercises the added feature.
2. After implementing the handler, Swift policy cases passed, but the CLI rejection case reproducibly reported `Missing expected rejection` for `--pids-limit=0`.
3. An isolated HTTP request recorder disproved a handler-validation defect: Docker CLI 29.8.2 encoded `--pids-limit=0` as **`PidsLimit:null`**, whereas `--pids-limit=-1` encoded **`PidsLimit:-1`**. The memory option encoded **`Memory:536870912`** as expected. No real Docker daemon or guest was used for this capture.
4. The fixture now uses `--pids-limit=-1` to exercise a real CLI resource update and separately sends raw `PidsLimit:0`, `MemorySwappiness:0` and `OomKillDisable:false` over HTTP. Those explicit pointer values must return 501 without changing the policy. The production validation was not weakened. The original test mistake came from assuming a CLI zero flag and an explicit JSON zero were equivalent.

No native VM, live service, shared builder, editor profile, long-run soak, remote CI or publication was involved. CPU/memory/resource updates remain unsupported. Native ownership is a point-in-time observation, not a cross-client transaction against simultaneous Apple CLI changes. Long-run testing remains deferred until core features are near mature.

## JavaScript / Node.js 26 standardization (2026-10-07)

The user superseded the earlier TypeScript/Bun requirement: use Node.js 26 and choose one scripting language throughout. DockAir now uses **JavaScript** for all Node-side scripts and tests, keeping the existing `.mjs` tools and VS Code `.js` extension. All five TypeScript test/helper files have been converted to `.mjs`; there are no remaining repository-owned TypeScript source files. Swift production code and Swift Testing remain unchanged apart from launching the detached-exec client fixture with Node instead of Bun.

- `.nvmrc` selects **26**, and CI reads that file instead of installing Node 22 plus Bun. `make test-scripts` and the Dev Containers package's `npm test` use `node --test`. No npm dependencies were added.
- The shared test helper uses native Node test/after hooks with the existing 15-second per-test bound and LIFO resource cleanup. Helper subprocesses use `process.execPath`; no separate runtime resolver or Bun APIs remain.
- `make check` passed on **Node v26.2.0**: **39 JavaScript tests** (15.259 s), strict Swift formatting, **156 enabled Swift tests / 181 total / 25 native skips** (2.044 s, excluding compilation). The real Docker CLI / fixture HTTP detached-exec check passed under Node.
- `npm test --prefix examples/devcontainers` independently passed the same **39 tests**. All **23 repository-owned JavaScript files** passed `node --check`; the three regression suites retain their assertion lines and test declarations. No active Bun or obsolete TypeScript fixture references remain, and `git diff --check` passed.
- Disposable negative checks verified that both deliberate test failure and test timeout return nonzero and still run all registered cleanup hooks in LIFO order.

No native VM, long-run soak or remote CI run was performed for this runtime-only follow-up. Earlier verification entries below are historical; this section supersedes their runtime/setup instructions.

## Core-first continuation: detached exec and TypeScript/Bun tests (2026-10-07)

**Historical results for `e4f532e`; the JavaScript/Node.js 26 section above supersedes the runtime configuration in this entry.**

The recovery hardening below was committed as `cf014a9`. The user then deferred all-day/long-run testing until core features are near mature and selected TypeScript with Bun for test scripts. No long-run harness changes were integrated. The [next milestones](../README.md#next-milestones) now prioritize core compatibility and short deterministic checks.

### Detached execution

`POST /exec/{id}/start` with `Detach:true` now returns ordinary HTTP 200 after a positive native startup notification, without waiting for command completion or upgrading the connection. A shared gate-held helper avoids reacquiring the POST handler's mutation gate. Output is drained/discarded without a frame queue. Tracked tasks preserve running/exit inspection and events, and existing container-removal/gateway-shutdown paths cancel and drain them. Startup failure and a missing runtime startup notification return errors rather than false success. Detached stdin remains explicitly unsupported; detached TTY without stdin retains resizing. Native cancellation remains cooperative, and detached execs do not survive gateway shutdown.

The new Bun/TypeScript client check first failed against the old implementation with HTTP **501**, then passed against the change using the real Docker CLI and Unix HTTP server with a **fixture runtime**, not a native VM. It verifies ordinary response framing, acknowledgment before completion, duplicate rejection, exact exit status and `docker exec --detach`. Focused Swift cases additionally cover held/cancelled startup, ownership/stopped/removed/shutdown boundaries, startup failure, absent startup notification, 8 MiB output without a consumer, both output channels, TTY sizing, and removal/shutdown drainage. The initial resize assertion exposed a fixture lacking the resize protocol implementation; the corrected fixture now records and verifies `[32,100]` then `[40,120]`. An older compatibility test still expected detached status 501; it now expects 200 while retaining its assertion that the Dockerode `stdin` transport hint cannot enable guest stdin.

### Short verification gate

- All **39 offline regressions** are now `.test.ts` files executed by **Bun 1.4.2**. A typed per-test helper awaits cleanup and preserves both test and cleanup failures. The production reconnect/generator and retained legacy integration helpers are still invoked with the real Node executable; Bun is not silently substituted for their runtime.
- `make check` passes: **39 Bun tests**, strict Swift formatting, **156 enabled Swift tests / 181 total / 25 native skips**. Bun completed in **18.43 s** and Swift tests in **2.061 s**, excluding compilation. The Swift suite includes the Bun-driven real Docker client check when Bun and Docker are installed.
- `make build` passes in **74.01 s** and refreshes only the repository's `bin/dockair`; it reports **0.19.0 / Docker API 1.45**. No release was published or installed globally.
- `git diff --check` and **133 local Markdown file targets** pass. CI is configured for Bun 1.4.2 plus Node 22; that remote CI run has not been observed here.

No native VM or all-day soak was run for this slice. Native services, the shared builder and normal editor profiles were not changed. The existing low-memory accumulated-state failure remains unresolved and is not a prerequisite for the next core feature.

## Offline IDE recovery hardening (2026-10-07)

**Summary.** This continuation hardens the existing reconnect client and its evidence gate; it does **not** establish new live IDE reliability. Hung local inspections now obey their budget, cancellation reaps a signal-resistant Docker client, and known Docker global options before `inspect` retain recovery without overriding explicit endpoint selection. The final API verifier rejects incomplete or contradictory traces before running its existing native-identity and host/guest content checks.

### Root cause and fix

- `scripts/docker-reconnect.mjs` previously checked the retry deadline only after awaiting the child. A hung child never returned to that check; forwarding a signal once also left the wrapper waiting if the child ignored it. Each retried inspection now has a timer for the **remaining shared budget**. Timeout discards partial JSON and returns a diagnostic; cancellation forwards the original signal and escalates after 250 ms, then preserves the caller's signal. Ordinary exec is never replayed or given an execution-duration limit. The optional shorter-budget diagnostic setting is documented in [Dev Containers](DEVCONTAINERS.md#automated-api-recovery-check).
- Command detection assumed `inspect`/`exec` occupied the first argument. It now consumes known global option values before locating the command. Explicit long and attached short host/context overrides still opt out. Subprocess regressions also check generated-wrapper quoting, selected-endpoint isolation, permissions, failure propagation and refusal to overwrite unrelated files.
- `verify-ide-api.mjs` previously counted success records and tested individual end durations, without proving complete paired operations or a successful challenged round. Synthetic traces demonstrated acceptance of unmatched/duplicate operations, a missing challenged success, duplicate outage evidence, negative durations, invalid timestamps, stale completion and success evidence removed into another run. `ide-api-evidence.mjs` now validates producer ordering, complete contiguous rounds, unique starts/ends/save states, finite bounded timing, recent round cadence/completion, and distinct outage-to-success relationships. The real Docker identity/content checks and separation from manual editor flags remain in the caller.

The prior CI gate ran Swift checks only. `make check` now includes all offline Node tests, with Node 22 configured in CI; `make test` remains Swift-only and `make test-scripts` is the standalone offline gate. No npm dependency installation is needed for these tests.

### Experiment ledger and validation

| Experiment | Result and boundary |
| --- | --- |
| Archived original helper with three new focused regressions | **0/3 passed**: hung inspection exceeded the shortened budget, signal-resistant child blocked cancellation, and a global-option-prefixed inspection failed instead of retrying. Each watchdog cleaned its disposable processes. |
| Independent default-budget control, with no timeout override | Original helper still waited at **32,010 ms** and required the watchdog. Updated helper returned status 1 at **30,043 ms**, with the timeout diagnostic and no partial stdout. Both used deliberately hung fake Docker clients, not native containers. |
| Original API verifier against 17 producer-shaped synthetic cases | **9 passed / 8 failed assertions**: the eight malformed cases above were incorrectly accepted. The healthy trace and existing rejection/identity controls passed. |
| Updated offline suite | **39/39 passed**: 14 reconnect, 5 generated-wrapper and 20 verifier tests. Verifier tests execute the real checker against disposable manifests/files plus an explicitly fake Docker client, including retained identity and host/guest mismatch rejection. |
| Retained real success-log replay, `dockair-ide-fqZniZ` | Pure validation accepts **37 document / 37 filesystem rounds**, two outages, **917,632 ms**. This reuses the October 6 log; it neither launches Code nor rechecks today's guest. |
| Retained failed-log replay, `dockair-ide-Pn7P2d` | Rejected because the API probe recorded a failure. The earlier accumulated-state failure is not reclassified as a success. |
| Combined local gate | `make check` passes on Node **26.2.0**: **39 Node tests**, strict Swift formatting, **140 enabled Swift tests / 165 total / 25 native skips**. Swift tests took **2.008 s**. Node 22 CI execution has not been observed in this session. |

No native VM, Apple service, shared builder or ordinary Code profile was changed. No fresh fifteen-minute/all-day soak was run. Repeated-client and accumulated-state low-memory reliability remain unresolved; this change makes future recovery evidence stricter rather than claiming that workload fixed.

## IDE inspection recovery and 512 MiB follow-up (2026-10-06)

The continuation resumes the remaining IDE-recovery task. Docker CLI **29.8.2**, Dev Containers **0.469.0** and the selected `dockair-vminit:0.42.0-io-0e5c9c706907` guest are used. Times in this record are UTC.

### Failure path and scoped client fix

A real `docker inspect --type container` against an absent private socket exits 1 and prints `[]` plus a Unix connection error. Installed Dev Containers source catches every inspection exception in `di`, returns no container, then throws `Container no longer exists` from authority resolution. The October 5 renderer log records that exact terminal error while independent inspection proved the native guest survived. A gateway restart necessarily closes its exec tunnels; absence of the socket is a transport failure, not evidence of guest removal.

The [reconnect helper](../scripts/docker-reconnect.mjs) retries only inspection failures identifying the selected Unix endpoint with ENOENT/ECONNREFUSED. It buffers failed-attempt output, preserves actual missing-container/API errors, and stops retrying after a 30-second budget or cancellation. Exec waits for socket availability before its first launch and is never replayed. Explicit host/context overrides, remote endpoints and other commands retain ordinary Docker behavior. Its generated fixture wrapper pins Node/Docker paths. The IDE session now records the selected init image for later private-gateway startup; cleanup can reopen that recorded store after an earlier runner already stopped it. No gateway, native service, shared builder, global Docker context or ordinary Code profile is reconfigured.

| Experiment | Result and limit |
| --- | --- |
| Initial 512 MiB API baseline, 06:58:16.357–07:13:19.357 | **37 document and 37 filesystem rounds**, no slow warnings/errors, maximum operation **497.399 ms**. Supported-API evidence only. |
| Inspection-only eight-second outage at 07:37:44 | Ordinary inspection failed in **21.970 ms**; retry inspection recovered in **8,317.578 ms**; genuine missing container failed in **48.727 ms**. Code management and extension-host WebSockets reconnected automatically. A separate helper shell launched during the gap and failed; inspection alone did not certify full recovery. |
| First exec-preflight replay | Failed before certification: scanning all arguments mistook the guest `sh -c` for a Docker context override. Parsing now stops at the Docker target and consumes known Docker option values. The regression includes `exec -u root TARGET sh -c …`. |
| Corrected exec preflight at 07:55:42 | Eight-second outage recovered inspection in **8,136.062 ms**, the guest write ran exactly once, and a real missing container failed in **41.316 ms**. |
| Same-guest client relaunch, 07:58:43.740–08:13:47.642 | **37 document and 37 filesystem rounds**, no slow warnings/errors, maximum **736.114 ms**; one live eight-second outage passed, followed by clean saves in the same client run. Not a two-outage certification. |
| Further same-guest client relaunch at 08:33:46 | Filesystem round 2 took **193,694.567 ms**, document save **189,703.901 ms**, and its document was closed. The delays began before planned outages. Later read/write calls were canceled when the isolated client was closed at **08:41:41.114**. This is a failed responsiveness run, even though some bytes eventually arrived. |
| Guest snapshot during that failure | Three surviving Code server/agent/pty generations, **85,924 KiB MemAvailable**, no swap. Retained processes/resource pressure are a candidate, not a proven cause; no memory-exhaustion diagnosis is claimed. |
| Outage scheduling gap exposed by that failed run | Two native inspection/exec controls passed, but an overdue save schedule had collapsed to zero delay. They do not certify fresh IDE recovery. The scheduler now refuses stale rounds; the final verifier requires two distinct rounds and an API call actually waiting across each outage. |
| Strict harness repair | Each API operation has a 30-second deadline, closed documents fail immediately, and old logs with longer operations cannot pass the final check. The runner waits for each challenged save before scheduling another outage. |
| Final reconnect regressions | All **six Node tests** pass in **3.023 s**, including output/error isolation, no mutation retries, binary exec/exit status, socket preflight, and inspection/exec cancellation. The first socket-listener test was blocked by the sandbox; its permitted rerun passes. |
| Existing Swift baseline | Strict formatting and **140 enabled tests / 165 total / 25 native skips** passed in **2.023 s**. The continuation changes client/test helpers and documentation; no Swift runtime code was changed in this session. |

The failed fixture was owner-scoped cleaned, with its profile, manifest and logs retained in `/private/tmp/dockair-ide-Pn7P2d`. The fresh strict fixture at `/private/tmp/dockair-ide-fqZniZ` passed **08:51:05.710–09:06:23.342 UTC**, **917.632 seconds**, with **37 document saves and 37 filesystem rounds**. Two eight-second outages challenged fresh rounds **26 and 27**; a document-open call and a document-save call actually waited across the gaps. Code recovered automatically in the same client run, every document remained open/clean, and final host/guest contents matched. The **512 MiB / one-CPU** guest retained native start **08:50:55.876 UTC**. Maximum operation time was **8,394.814 ms**; outside intervals overlapping the planned outages it was **1,766.931 ms**. All four five-second warnings belonged to the two deliberate outages; no API error occurred. `apiProbeResults` records this API result without setting manual editor flags. The client, container, generated image tag and private gateway were cleaned; its resource store is empty and socket absent. Native inventory contains only the pre-existing builder, whose creation/start remain **2026-10-05T10:09:24/10:09:28Z**. The generated `bin/docker-ide` wrapper passes shell syntax and real Docker version forwarding; its generator provides the ordinary-endpoint Code setting without changing app preferences. The [repeatable workflow](DEVCONTAINERS.md#automated-api-recovery-check) keeps API results separate from manual editor-ready flags. A passing fresh-guest control cannot erase the failed accumulated-state replay, establish all-day reliability or justify killing other users server processes.


The follow-up cleanup audit found that `docker rm --volumes` had retained each fixture's named `vscode` volume. The cleanup helper now explicitly removes named volumes through the recorded private gateway. Repeating cleanup on both fixtures passed. The final audit reads the actual persisted `Containers`, `Networks` and `Volumes` fields and confirms all are empty, both volume directories are empty, sockets and generated image tags are absent, and no fixture client, gateway or replay process remains. The shared builder still has its original creation/start times; profiles, manifests and logs remain available for diagnosis.

## Guest I/O deadlock investigation (2026-10-05)

A disposable diagnostic runtime omitted the PID namespace only for `dockair-guest-io-debug-1005`, exposing that VM's `vminitd` through `/proc/1`. All host I/O changes from the rejected candidates were reverted. The test's main process independently recorded kernel stacks to `/private/tmp/dockair-guest-io-debug/guest-stacks.log`; it did not depend on exec output remaining responsive.

At **09:03:30 UTC**, a native 5 MiB duplex transfer timed out after **215,268 bytes**. Guest-init thread **109**, previously waiting in epoll on descriptor **10**, was blocked in `anon_pipe_write`, syscall `write(29, …, 4096)`. Descriptor 29 was blocking (`flags: 01`) and pointed to **pipe:[139]**. The transfer's `cat` process **417** read stdin from that same pipe and was itself blocked in `anon_pipe_write` to stdout **pipe:[141]**. The guest-init epoll set contained the read end of pipe 141 (descriptor 31). Killing only the identified test `cat` returned thread 109 to `do_epoll_wait`. This establishes the circular wait in the shared guest I/O relay, explaining why moving host writes off Swift's cooperative executor did not resolve it. The diagnostic namespace change is not a production fix and is never installed globally.

Source tracing matches the capture: `Epoll.add` makes only the registered reader nonblocking; `IOPair` writes synchronously to the unregistered, blocking destination on the single `ProcessSupervisor` event thread. The historical `scripts/patches/containerization-0.42.0-io-backpressure.patch` (removed after the upstream fix) registers a duplicate destination descriptor for nonblocking writable events, preserves a single page of pending bytes, resumes both ends after backpressure, and yields after 64 pump iterations. Duplicating the descriptor avoids colliding with a terminal's other relay subscription. EOF/close drains pending bytes asynchronously; interrupted syscalls retry. Host stdin/output changes from earlier rejected candidates are absent.

The candidate and an unchanged negative control were compiled with Swift **6.3.3** in an isolated Linux VM from Containerization **0.42.0**, revision `c0185aea5c04fcd4d1cfe9359e0066a380835403`. Both use the same glibc/library packaging. The first candidate image panicked in the dynamic loader because the stock pre-procfs executable placeholder is relative. An absolute `/proc/self/exe -> /sbin/vminitd` placeholder fixes packaging; the failed boot and a premature test against the unstarted guest are not counted as relay tests. A chroot loader check reached the expected mount-permission boundary, then the corrected image booted normally.

| Experiment | Result |
| --- | --- |
| Matched unpatched guest | Empty EOF passed; first 5 MiB round trip stalled after **2,197,372 bytes**, killed at **20 s**. |
| Patched native guest | Five 5 MiB rounds and **twelve concurrent 50 MiB transfers** passed exact length/hash; each concurrent transfer took **430–576 ms**. |
| Backpressure and stream lifecycle | Paused stdout, delayed stdin consumption, 20 MiB stderr duplex, empty EOF, nonzero exit, and TTY output passed. Unrelated exec while stdout was paused completed in **79 ms**. Killing the identified blocked-reader test process completed in **68 ms**, returned 137, and subsequent exec remained responsive. |
| DockAir selected init image | `DOCKAIR_INIT_IMAGE` selects the image for newly created guests, including the native API's explicit `initImage` argument. Five Docker 5 MiB rounds passed in **453–579 ms**. The original native system default is unchanged. |
| Live IDE plus concurrent transfers | Fresh `/private/tmp/dockair-ide-AVpN7D`, 2 GiB, timer flag confirmed in launch arguments. Twelve mixed Docker/native 50 MiB transfers with 3.5-second paused readers passed while the API save probe continued. |
| Full IDE API soak | **09:30:51.344–09:45:53.748 UTC**, **37 document save/read-back rounds**, no five-second warnings/errors, maximum measured operation **412.077 ms**. This is supported-API evidence, not a new manual editor-ready/reconnect certification. The isolated client/guest/image/gateway were cleaned afterward. |
| Local checks | Strict formatting and **139 enabled tests / 164 total / 25 native skips** passed in **2.085 s**. |

The first validated image used manifest `sha256:173e9b6042c47dec3775170fd686451c4d16d6a5f9e1e49d1f32ab3f35c3dcac`. The repository Dockerfile rebuild subsequently completed successfully and now supplies `dockair-vminit:0.42.0-io-0e5c9c706907`: index `sha256:60b91be356576de39e3cb50894cbadf1c47a41c0a3693fc715810f16035cc4ff`, manifest `sha256:094ccc2932f80d11accb86b592aa7237b05ea5fe9a112444e031226cdb027624`. Both final saved stress commands (`--stress` and `--native --stress`) passed against that rebuilt image, including five sequential 5 MiB transfers, twelve concurrent 50 MiB transfers, empty EOF, backpressure, delayed stdin, stderr, exit status, TTY and cancellation. Cancellation of the identified backpressured process completed in **65.631 ms through Docker** and **47.501 ms natively**, followed by a responsive exec. An initial short-tag launch exposed upstream default-reference normalization behavior; DockAir now normalizes the selected reference before configuring it. The short-tag replay and both final stress runs pass. The historical `scripts/build-guest-init.mjs` rebuild helper (also removed after the upstream fix) pins the upstream checkout and base-image digests, applies the saved patch, and tags by patch hash. It now preserves existing builder resources, SSH and managed color environment settings.

### Separate host-network failure during validation

New test VMs had `eth0` administratively up but **NO-CARRIER**, zero received packets and dropped outbound packets, before the guest patch was used. Restarting the disposable build VM did not restore the link. Its dependencies were fetched through a temporary Unix-socket proxy restricted to Ubuntu/GitHub hosts. NAT and host-only network-plugin startup both returned **VMNET_FAILURE (1001)**. The first diagnostic network job repeatedly exited with code 1 and held the API's network-create lock while its client awaited status. That owned job was booted out; restarting only the native API cleared the request queue but did not cure vmnet creation. A deprecated entitlement-inspection command gave a misleading warning; supported signature/entitlement checks passed, so no signing change was made.

The native matrix was stopped while network creation remained stuck. Archive/copy, volumes, automatic removal, delayed exit observation, cancellation, interactive exec, supervision and gateway recovery cases passed; automatic HTTP publication failed. Build/Dev Containers/Testcontainers opt-in cases were skipped in that invocation. It is **not a full passing matrix**. The normal native image-build command subsequently recreated the shared builder at **09:40:35 UTC** because its managed environment added `NO_COLOR=true`; CPU/memory stayed 2 CPUs/2 GiB. Its previous cache may need rebuilding. The new builder also lacked connectivity, so the repository image rebuild was canceled during dependency fetching. The helper was corrected to preserve those settings; no cache-prune command was issued. At that point broad daily-development readiness remained blocked by host networking, separately from the validated guest I/O fix.

Recovery then stopped the native services at **09:57:53 UTC** and started them at **09:58:08 UTC**, after the owned test guests were removed and the shared builder was stopped. Restarting the same builder restored carrier and an external Ubuntu HTTP fetch; creating and deleting a fresh native network also passed. No Mac reboot, VPN change, image deletion or cache prune was required. The corrected image-build helper retained the builder identity (creation **09:40:35 UTC**, restart **09:58:41 UTC**) throughout the successful rebuild. The earlier CLI-triggered builder replacement and possible cache loss remain recorded above.

### Shared builder configuration discovered by the recovered matrix

The first recovered, fully enabled native matrix passed **26/28 cases in 135.855 s**. Networking, automatic ports, Compose, registry Dev Containers and Testcontainers recovered. The classic Docker build recreated the shared builder at **10:09:24 UTC** with `NO_COLOR` removed; its start changed to **10:09:28 UTC**. A concurrent remote Buildx request failed its h2c upgrade with 500, and the UID workflow selected the unsupported docker-container driver while the builder was unavailable. These failures are not guest-relay regressions and are not counted as passing coverage.

Apple Container's `BuilderStart` compares resources, managed color environment, image and SSH configuration on every classic build. DockAir's classic build now retains the observed builder CPU/memory, `NO_COLOR`, `BUILDKIT_COLORS` and SSH mode; missing required SSH-agent configuration fails before launching the CLI. A regression covers conflicting inherited color settings, 4 GiB/4 CPU preservation and missing-agent rejection. The native classic-build scenario now checks both builder creation and start timestamps across the build. Concurrent external builder reconfiguration is outside this guarantee.

The next matrix, with deliberately conflicting `NO_COLOR=1`, passed **27/28 in 135.885 s**. Builder creation/start remained **10:09:24/10:09:28 UTC**, the classic-build identity assertion passed, and the UID-derived image workflow passed. The sole failure was an owned Buildx proof container's unforced removal receiving the documented five-second teardown `503`. Its test now retries only that exact transient response with a 30-second deadline; other failures still propagate, and the production teardown limit is unchanged. Strict local checks after the builder fix passed **140 enabled / 165 total / 25 native skips in 2.011 s**.

### Final supported-workflow result

The final fully enabled concurrent matrix passed **all 28 native cases in 143.521 s**, with `NO_COLOR=1` deliberately differing from the shared builder. Buildx sessions passed in **118.050 s**, UID-derived images in **122.948 s**, and service DNS/Compose in **143.521 s**. Builder creation/start stayed **10:09:24/10:09:28 UTC**. Both final saved guest-stream stress modes passed against the repository-built image. Strict Swift formatting, JavaScript syntax, `git diff --check` and **116 local Markdown link targets** passed. The final release build completed and `bin/dockair version` reports **0.19.0 / Docker API 1.45**. The test gateway was stopped; native inventory contains only the running shared builder and the built-in default network. The isolated IDE window was already closed; the user's ordinary Code window was not modified.

This supports daily use of the documented development workflows **with the selected patched guest and the covered-window timer workaround**. It does not establish full Docker parity, all-day/low-memory IDE stability, or automatic recovery across the earlier gateway-inspect race. Existing guests need recreation to acquire the patched init image. Earlier builder replacements may have discarded build cache; the final runs preserve the current builder.

## Follow-up IDE reproduction (2026-10-05)

The user requested completion of the remaining intermittent IDE failure after the bounded passing runs below. A fresh 2 GiB fixture was prepared at `/private/tmp/dockair-ide-0xL0bQ`. A disposable local extension measures VS Code's supported `workspace.fs` write/read calls separately from `WorkspaceEdit` plus `TextDocument.save`, then verifies exact read-back contents. It writes dedicated probe files in the remote test workspace and records operation durations and a local extension-host heartbeat. These are automated API checks, not manual editor-ready checkpoints.

The initial extension-development launch restored a local folder and produced only `file`-scheme activation events; it provides no remote evidence. Loading the same probe only into the isolated extension directory and opening the known Dev Container URI through the official Code launcher produced `vscode-remote` activation at **07:44:25.323 UTC**. Thirty-six document rounds passed, then round 37 failed immediately with `Document has been closed`: the probe retained an unopened document past Code's cached-model lifetime. Reopening on each round fixes that probe defect. Reusing a restored document then produced an immediate `File Modified Since` error; a unique document filename per run removes that setup conflict. Neither probe error is counted as the original save stall.

The corrected probe independently reproduced failures. Evidence remains in `/private/tmp/dockair-ide-0xL0bQ`; timestamps below are UTC. No automated API result is counted as a manual editor-ready checkpoint.

| Control | Result |
| --- | --- |
| Gateway restart at 07:57 | Dev Containers attempted `docker inspect` while the private socket was absent, reported `Container no longer exists`, and abandoned management reconnection. Inspection afterward confirmed the same running guest and original start time **07:36:53.143**. Reopening the client restored saving. |
| Ordinary launch at 08:00:02 | Eighteen document/filesystem rounds passed; both calls in round 19 stalled during a 5 MiB exec transfer. They were canceled after about **486 seconds** by a client reload. The user confirmed that reload was manual; it is not automatic recovery. |
| Second large-transfer intervention | Saving stalled again. At **08:11:46.768**, only the identified test `cat` process was killed. Both pending operations completed at **08:11:46.877**, after about **57 seconds**, in the same extension-host run. Later minute-spaced delays still occurred, so this intervention does not explain every IDE symptom. |
| First timer-flag API control | `--disable-background-timer-throttling` reached the actual renderer. **28 document rounds over 332 seconds** passed; longest operation **455 ms**, with one-minute idle intervals after the first two minutes. Window coverage for this first control is unconfirmed. |
| User-confirmed covered ordinary replay | Same guest/profile, flag removed, activation **08:31:27.033**. Round 27 delayed `workspace.fs.writeFile` by **37.196 s** and `TextDocument.save` by **35.650 s**. Earlier rounds passed. |
| Covered timer-flag replay | Same guest/profile, flag restored and confirmed on renderer PID 89448. Activation **08:38:01.389**, stopped **08:45:57.939**: **29 document rounds and 30 filesystem rounds over 476.550 s**, no five-second warnings, maximum operation **3.366 s**. Each loop uses five-second spacing initially, then one-minute gaps. This supports a bounded covered-window workaround; it does not certify indefinite use, manual UI readiness, or native stream reliability. |

Large duplex transfers also expose a native-runtime issue independently of VS Code. The saved `examples/devcontainers/verify-exec-stream.mjs` runs five exact 5 MiB round trips in one owned guest and always removes that guest after a timeout. Plain Alpine and the Feature image each passed a single Docker transfer, and a five-round Docker control passed. A five-round direct native control passed three rounds, then stalled on round four after **1,345,036 bytes**. Other clean-guest Docker and native controls also stalled. This is intermittent, not an image-specific or universally failing operation. Initial harness setup used a reserved label and was rejected before creating a guest; the saved harness uses a permitted ownership label.

Stack samples located blocked writes in the native `LinuxProcess.startStdinRelay`, while fresh small DockAir execs still completed in **47 ms**. Isolated upstream candidates were built under `/private/tmp/dockair-runtime-stdin-fix` and selected only for uniquely named disposable guests by pre-registering their individual launchd services. The installed runtime and shared builder were unchanged. Moving stdin writes onto Dispatch passed ten sequential 5 MiB transfers; an otherwise identical build without that change failed its first transfer after **3,907,584 bytes**. However, the candidate failed four concurrent 50 MiB transfers, so it was rejected as an adequate fix. Replacing the native output readiness callbacks with dedicated POSIX read loops alone also failed that concurrent check; combining both changes failed too. These failed controls remain evidence; none of the candidates is recommended for installation. The guest `vminitd` source also dispatches I/O callbacks on a shared supervisor thread, which warrants investigation, but no guest-side deadlock cause has been validated. A `/proc/1` check inside the container observed the container's PID namespace, not `vminitd`, and supplies no guest-init stack evidence.

The isolated client was closed and all additional candidate/control guests were removed. Ordinary helper cleanup removes the IDE guest, generated image and private gateway while retaining logs, profiles and probe data. No candidate patch is included in the production source or installed runtime. The saved reproducer and optional `DOCKAIR_IDE_TIMER_CONTROL=1` helper setting pass JavaScript syntax checks; `git diff --check` and all **111 local Markdown link targets** checked in the root README and documentation pass. Earlier Swift/native suite results below remain historical coverage, not proof that the newly reproduced stream issue is resolved.

## Development compatibility investigation (2026-10-05)

The current working tree adds Docker container rename and a read-only native image source for Docker-driver Buildx. Rename preserves the native identity and guest hostname; creating a replacement with the old Docker name allocates a separate native identity. The native `nativeBuildKitSessions` regression now derives an image from a freshly loaded local-only base, checks its inherited environment and 160 KiB file, and verifies that a same-named Dockerfile stage still executes. The focused source-policy/content run took **15.439 seconds**. A clean full native matrix subsequently passed all **26 cases in 110.426 seconds**, including Docker/Buildx, Compose recreation, Dev Containers and Testcontainers. A fresh large Ubuntu base also completed a cold download and local-output proof. A later ordinary-launch 2 GiB IDE replay passes the editor-ready ten-minute recovery soak; earlier intermittent IDE failures and an earlier concurrent build-stream failure are retained below.

The experiment ledger records failures as well as passing controls:

| Experiment | Result and implication |
| --- | --- |
| Baseline strict local check | 134 enabled tests passed; 23 opt-in native skips. |
| Full concurrent native matrix | Compose attempted a rename during recreation and received `501`; BuildKit and supervision also failed under combined load. These failures remain in the ledger rather than being erased by narrower passing runs. |
| Rename fixture before/after implementation | Missing route reproduced `501`; two focused tests pass with preserved native identity, old-name reuse, ownership checks and failed-persistence rollback. |
| Three native Compose suites after rename | DNS, multiple networks and supervision initially passed in **39.718 s**; the later replay including forced recreation passed in **68.130 s**. |
| Fresh Python 3.13.9 slim cold-build control | Registry download and local proof output passed. This smaller image does not disprove the previously observed larger-image failures. |
| Existing UID boundary harness | Published-base UID rewrite passed; forced CLI and modern Buildx local-base resolution failed as documented. |
| Initial OCI source adapter | Local-base lookup still used the registry. Tracing identified modern Buildx's empty Control frontend and nested LLBBridge calls carrying `buildkit-controlapi-buildid`. |
| HTTP/2 range regression | A 170,000-byte read reproduced `RST_STREAM CANCEL`. Waiting for stream closure after the final frame allows buffered DATA to drain; six range/authorization/error cases then passed. AsyncChannel writes acknowledge enqueueing rather than completed HTTP/2 delivery. |
| LLDB attempt | The breakpoint resolved in `BuildKitImages.rewriteFrontend`, but macOS denied debugger attachment. Source tracing and disposable instrumentation supplied the remaining evidence. |
| Exact-policy conversion | Wildcard and exact-selector DENY controls produced the expected policy error, proving the builder received and matched the policy. BuildKit's EXACT formatter keeps the source identifier during CONVERT, explaining continued registry resolution. |
| Literal wildcard conversion | The shared BuildKit **0.26.2** process crashed with `fatal error: concurrent map writes` in `sourcepolicy.(*wildcardCache).Match`. The builder was restored with its existing disk/cache; its start timestamp consequently changed. The adapter switched to escaped, anchored REGEX selectors to avoid that mutable cache. |
| Anchored regex conversion | OCI resolution reached the reverse session, but the content RPC header used `oci:dockair-native-…`; handling its namespace removed `unknown service containerd.services.content.v1.Content`. The complete native Buildx regression then passed. |
| Worker metadata-cache control | A worker that already cached the manifest requested a layer directly and was denied by the initial root-only graph. Preloading reachable index/manifest metadata before forwarding authorizes that layer without depending on another ancestor fetch. |
| Large content and bandwidth-probe fixture | Exact 1,700,000-byte range, session/store/digest isolation, invalid ranges, finished-session revocation and 300 PINGs pass. Content is read in chunks of at most 64 KiB; bounded control-frame allowance is 16,384 per 30 seconds. |
| Positive CLI UID replay | The published base, forced CLI Linux-host branch with its local-only base, home ownership, Feature execution and non-root host-workspace write pass. The paired Buildx/UID run passed in **27.092 s**. |
| Fresh Ubuntu cold build | `mcr.microsoft.com/devcontainers/base:ubuntu-24.04` downloaded **155.71 MB, 74.30 MB, 28.86 MB and 13.46 MB** layers through Docker-driver Buildx and returned the exact local-output proof. Shared cache was retained afterward. |
| First full matrix after the image adapter | **24/26 passed in 108.173 s**; Docker-driver Buildx and published UID setup received HTTP/2 `CANCEL` resets. This remains an intermittent failure, not an established resource-pressure diagnosis. |
| Instrumented concurrent replays | All 26 native cases passed in **117.709 s** and **111.263 s**. A SwiftNIO window-update error appeared in passing requests too; a standalone window-refill test also passed, so that error alone is insufficient to explain the resets. |
| Concurrent proxy drain negative control | Sixteen RPCs with paused readers and 1.7 MiB responses failed with `CANCEL` in **1.542 s** when the downstream stream-drain wait was removed. Restoring it passed in **1.638 s**. The smaller 200 KiB control passed even without the wait and was strengthened rather than treated as proof. |
| Clean concurrent native replay | All **26 native cases passed in 110.426 s** with diagnostics removed. Local-base derivation succeeds; explicit `--pull` fails against the local-only tag in the registry as expected. Three passing matrix runs do not erase the earlier intermittent failure. |
| Final strict local check | Strict formatting and **139 enabled tests** pass (**162 total, 23 opt-in native skips**) in **2.128 s**, including the concurrent RPC regression. The first final check stopped at indentation in the new pull test; formatting fixed it before tests ran. |
| Release executable | `bin/dockair version` reports **0.19.0**, Docker API **1.45**. |
| Two direct Swift invocations | Command Line Tools lacked the Testing macro plugin. Neither invocation ran the integration; rerunning through the repository's Xcode configuration fixed the toolchain error. `make test-native FILTER=…` now honors the requested filter. |

Native content access is scoped to the active session and descriptors reachable from its image roots. Only content Info/Read methods are served, reads use at most 64 KiB per chunk, and finishing a build revokes its descriptor graph. Source policies use literal anchored references, preserve explicit pull mode and an existing Control source policy, and leave Dockerfile stage names intact. The protocol fixture verifies fields added by callers survive adaptation and unrelated build IDs receive no policy. Temporary deny/trace probes were removed.

The [Compose development application](../examples/compose-development/README.md) adds a built Python HTTP service and PostgreSQL 17.6 with an ext4 volume. The private release-gateway replay verifies automatic loopback publication, service DNS, a committed database increment, host bind edits, app force recreation and database persistence after both services are removed and recreated. Its dependency-free Node verifier is also covered by `nativeComposeDevelopment`.

| Additional experiment | Result and implication |
| --- | --- |
| First application write and repeated reproduction | POST returned 503, but a direct SQL increment returned 2, proving the first write committed. `psql` appended `UPDATE 1` to the numeric output; the example's integer conversion failed. `--quiet` suppresses command tags; writes remain single-attempt. |
| Corrected release-gateway application replay | Build, health, DNS, published HTTP, host edits, app force recreation and database persistence passed; the unique project, data volume and app image were removed. |
| First native invocation | Missing `DOCKAIR_TEST_BUILD=1` skipped the test; it supplied no native evidence. |
| Enabled native application replay | Failed in **7.693 s** because the app initialized before `db` DNS converged. The existing DNS contract publishes records asynchronously. Bounded idempotent initialization retries address this fixture startup race. |
| Native application with bounded initialization | Passed in **30.337 s**, including exact data, new app/database IDs and persistence; gateway containers, volumes and networks were empty after cleanup. |
| First Compose Dev Containers CLI replay | Failed in **1.309 s** before gateway build execution: Compose 5.6.0's Bake client denied reading the CLI-generated Dockerfile outside its context. |
| Compose CLI generated files inside the owned context | Passed in **16.155 s** with CLI 0.89.0: application/database startup, guest HTTP, `/app` and remote environment, lifecycle markers, guest-to-host write, reuse and restart. `TMPDIR` is scoped to child processes inside the temporary workspace; ordinary Bake entitlement checks remain enabled. |
| Strict local check after both scenarios | **139 enabled tests** passed, **164 total / 25 native skips**, in **1.985 s** excluding compilation. |
| Expanded concurrent native matrix | All **28 cases** passed in **162.313 s**; Compose development took **127.862 s**, Compose Dev Containers **109.720 s**, Buildx **135.191 s** and UID **139.124 s**. Two transient DNS helper-readiness errors recovered before their suites passed. No build `CANCEL` failure occurred. Cleanup left only the shared builder and current isolated IDE guest. |

The new Compose CLI configuration uses root, disables UID updating and environment probing, and retains the application command. It does not certify arbitrary Compose configurations or GUI recovery. The [Compose 5.6.0 source](https://github.com/docker/compose/blob/v5.6.0/pkg/compose/build_bake.go) and [Bake filesystem entitlement reference](https://docs.docker.com/reference/cli/docker/buildx/bake/#allow-extra-privileged-entitlement---allow) explain the client-side generated-file boundary. No wildcard filesystem grant or shared client reconfiguration was added.

A fresh protocol-3 IDE fixture at **2 GiB / one CPU** was prepared in `/private/tmp/dockair-ide-cqanLf` using the release gateway. The computer tool could read the local test window but returned `noWindowsAvailable`, invalid accessibility elements and a ScreenCaptureKit capture error for input attempts; its screenshot and accessibility text also disagreed. The user confirmed that the visible window responds normally. No remote-editor save checkpoint or soak has been counted from this attempt, and these tool failures do not establish a gateway/IDE runtime failure. The earlier pending-save evidence above remains unresolved.

On the next goal continuation, the same fixture still had no editor checkpoints. Selecting the exact test window through Code's Window menu did not restore keyboard input. Closing the disposable window reported `noWindowsAvailable` but changed the observed workspace to an empty app window; its recorded isolated profile/workspace was then reopened through the official Code launcher. A fresh **Reopen in Container** notification appeared, but its input attempt returned an invalid accessibility element. Independent bounded Docker controls before and after this window replay verified a running guest with the original start time, no `.vscode-server` process and zero checkpoints at **00:18:44 UTC on October 5**. That attempt had not attached. No proof file was synthesized.

Keyboard input subsequently recovered in the same isolated window. **Reopen in Container** attached to the existing guest, and its integrated terminal produced the Feature/architecture proof. Every subsequent proof edit used the remote editor. Protocol 3's initial, repeat, normal **Developer: Reload Window**, gateway reconnect and settled checkpoints passed, each with an observed completed save. The guest retained its original **2026-10-04T23:36:57.429Z** native start time.

| IDE checkpoint | UTC, October 5 | Result |
| --- | --- | --- |
| Initial editor save | 00:23:34.712 | Exact host/guest contents and editor-ready observation passed. |
| Repeat after idle | 00:25:30.893 | Passed on the same native run. |
| Normal window reload | 00:29:22.468 | Passed after the window reattached. |
| Private gateway restart | 00:29:26.972 | Guest remained running. |
| Reconnect save | 00:30:11.750 | Passed after Code's reload prompt. |
| Settled save | 00:31:30.990 | Passed after more than 60 seconds. |
| Baseline verification | 00:31:34.211 | All five stages passed; this flag was subsequently cleared by the soak failure. |

The soak began at **00:31:38.576 UTC**. Five spaced fresh saves passed at **00:33:12.622**, **00:34:17.267**, **00:36:01.515**, **00:37:56.440** and **00:39:56.408**. Additional private gateways restarted after rounds two and four, at **00:34:20.759** and **00:38:00.056**; Code reloaded and reattached after each. The sixth challenge was issued at **00:40:00.622** and edited after the ten-minute threshold, but it remained dirty with **Writing into file...**, initially absent from the host file. `editor-failed` recorded stage `soak-6` and cleared completion flags. No successful soak verification is claimed.

During this final save stall, gateway exec returned the expected output in **0.050 s** and direct Apple Container exec in **0.086 s**. Both reported approximately **1,082,000 KiB MemAvailable**. Renderer logs recorded `onWillSaveTextDocument` timeouts and recurring remote extension-host unresponsive/responsive transitions. The guest contained four surviving Code server trees from the reconnects. These observations do not establish memory exhaustion or a native-exec deadlock.

Node debugger inspection reached the current extension host **7182**, Code server **7098**, and tunnel processes **7111 / 7132**. Their sampled socket queues were empty and reads active; the tunnel byte counters matched the connected server's counters. An initial attempt to close the debugger with a dynamic import did not release its listener, so subsequent requests still targeted PID 7182 and supplied no evidence for the other processes. The corrected control used Node's built-in module accessor, checked each actual PID and closed its debugger. The save eventually reached disk and the UI cleared, while the repeated responsiveness pauses remain recorded. Late delivery does not certify the requested stable soak or identify a transport fix.

Further controls in the same fixture narrowed the failure:

| Live diagnostic | Result and implication |
| --- | --- |
| Two gateway and one native persistent echo controls | Each passed fourteen fresh small writes separated by five seconds. After startup, replies took approximately **0.7–1.9 ms**. No general idle-period exec stall was reproduced. |
| Fresh remote-editor Save As | A separate diagnostic file remained in the remote Save As progress state, then eventually saved. The main proof was not replaced or synthesized. |
| Guest Code thread wait sites | The current server and extension host were waiting in epoll/futex calls; no sampled thread was waiting on a filesystem request. |
| Gateway LLDB and host samples | Attachment to the validated current private gateway **73133** succeeded; it detached normally afterward. Threads included ordinary pipe reads and event-loop waits. The local Dev Containers extension host **73147** and gateway were also sampled. This does not retroactively supply a stack for the earlier denied/stale debugger attempts. |
| Management protocol inspection | WebSocket incoming buffer length **0**, no flow-manager read/write queue, and only **2** outgoing messages awaiting acknowledgement. The filesystem provider had no held resource lock or open write handle. |
| Bounded filesystem method trace | The second GUI diagnostic edit was issued at **01:09:21.652 UTC**. The traced `stat` arrived at **01:10:26.208** and completed in **2 ms**; `writeFile` arrived at **01:11:26.208** and completed in **6 ms**. The trace recorded only method names/times, and its original channel was restored before cleanup. The delay preceded filesystem execution. |

The repeated minute-aligned recovery makes client background scheduling a candidate for a separate control, not an established cause. [Electron's visibility documentation](https://www.electronjs.org/docs/latest/api/browser-window) includes macOS window occlusion, and [Chromium's timer documentation](https://developer.chrome.com/blog/timer-throttling-in-chrome-88) describes minute-batched hidden-page timers. The installed Code `mainImpl.js` sets `backgroundThrottling: false` for Sessions windows, while the tested ordinary workbench uses its normal defaults. An isolated client launch disabling only background timer throttling is the next differential; no gateway workaround or global Code preference has been added.

The isolated window was closed and normal owner-scoped cleanup removed its guest, generated image and private gateway. The shared builder/cache remain. Its proof, manifest, bounded echo controls, debugger state and host samples remain under `/private/tmp/dockair-ide-cqanLf`.

A new **2 GiB / one CPU** fixture at `/private/tmp/dockair-ide-Kxywlw` was launched with only `--disable-background-timer-throttling` added to the ordinary isolated Code arguments. Its manifest records the experimental arguments; process inspection confirmed the flag reached the remote workbench renderer. The user confirmed that the earlier window was mostly covered. Initial automation again encountered `noWindowsAvailable`, invalid elements and capture failure, so those input attempts supply no timer-control result. After the user brought the new window forward, guest terminal execution and all five protocol-3 editor-ready stages passed. The foreground hold was released before the settled check, allowing the user to resume other applications. Foreground placement is an additional changed condition: these checks alone cannot attribute improvement to the launch flag. The timer-control soak passed: **six spaced fresh saves over 643.354 seconds**, with private gateway restarts after rounds two and four. Every save cleared in the editor and passed exact host/guest contents and unchanged-run checks. `soak.verifiedAt` is **2026-10-05T01:40:18.884Z**. The timer-control manifest and proof are preserved as `session-timer-control.json` and `timer-control-proof.txt`; the canonical manifest now begins a same-profile control with the timer flag removed. Window occlusion during the successful soak has not yet been confirmed, so neither a timer root cause nor ordinary-launch stability is claimed. The guest retained native start time **2026-10-05T01:14:13.235Z**.

| Timer-control checkpoint | UTC, October 5 | Result |
| --- | --- | --- |
| initial | 01:24:30.358 | Editor-ready exact-content check passed. |
| repeat | 01:26:04.987 | Editor-ready exact-content check passed. |
| reload | 01:26:51.782 | Editor-ready exact-content check passed. |
| reconnect | 01:27:41.180 | Editor-ready exact-content check passed. |
| settled | 01:29:25.389 | Editor-ready exact-content check passed. |

The same-profile ordinary-launch comparison has passed all five editor-ready stages with fresh random challenges. Real renderer inspection confirmed the timer flag is absent. An initial process scan included its own inspection command and incorrectly reported flagged processes; that scan was discarded before any checkpoint. The ordinary-launch soak also passed: **six spaced fresh editor-ready saves over 641.700 seconds**, with gateway restarts after rounds two and four. A transient fifth-save dirty marker cleared before verification; no checkpoint was counted while it was pending. The same container ID and original native start time were retained. Its completed manifest/proof are archived as `session-default-completed.json` and `default-control-proof.txt`. The timer flag is therefore unnecessary for this passing setup; occlusion is unconfirmed and the earlier failing runs remain unexplained. This establishes bounded 2 GiB recovery coverage, not indefinite/background or 512 MiB IDE reliability.

The completed isolated client was closed and owner-scoped cleanup removed its guest, image tags and private gateway. Both control manifests/proofs and renderer diagnostics remain under `/private/tmp/dockair-ide-Kxywlw`; the shared builder/cache were preserved.

Node syntax, Python compilation without writing bytecode, configuration JSON and whitespace checks passed. All **115** local documentation targets in the repository-owned guides/examples exist. The first link-check invocation also traversed installed dependencies and reported their unpublished relative links; the scoped rerun excluded `node_modules`. The two new development scenarios do not reset Apple's shared builder, delete its cache or change Docker's selected context.

## 0.18.0 task 2: registry templates, UID controls and editor forwarding (2026-10-04)

The broader Dev Containers checks use CLI **0.89.0**, Node **26.2.0**, Docker **29.8.2**, Buildx **0.37.2**, VS Code **1.140.0** and Dev Containers **0.469.0** on the existing Apple Container service. This work adds verification helpers and documentation; it does not change gateway runtime behavior. The preceding implementation and failed IDE recovery evidence were committed as `c464933` after strict formatting and **134 enabled tests** passed (**155 total, 21 native skips**, 0.589 seconds excluding compilation).

The [registry scenario](../examples/devcontainers/verify-registry.mjs) applies official Alpine **3.5.0** (`imageVariant: 3.22`) and existing-Dockerfile **1.3.2** OCI templates, adds the public `common-utils:2` Feature, and verifies generated configuration, executable tools, workspace/lifecycle behavior, digest locking, frozen reuse and restart. The Feature resolved to **2.7.0**, OCI digest/integrity `sha256:3f63bbee7418dc940d9e5e7ab93ef3049acfe4dba3085b17ee45fe307fdba4e5`. Root, no environment probe/automatic UID update, one CPU and 1 GiB are explicit test overrides. The existing-Dockerfile case keeps the generated `.devcontainer/Dockerfile` and parent context. The final two-template native run passed in **44.151 seconds** (44.152 seconds for the suite).

The [UID scenario](../examples/devcontainers/verify-uid.mjs) executes the pinned CLI's actual UID Dockerfile against a published base, then checks user IDs and `/home/vscode` ownership. Host `503:20` becomes guest `503:1000`: the script deliberately preserves GID 1000 because Alpine's existing `dialout` group owns requested GID 20. The test derives that expected behavior from the base's group table. CLI 0.89.0 skips UID rewriting on macOS; a disposable process-platform preloader forces its Linux-host branch without modifying the installed CLI. The generated CLI UID build fails with a local-only base. Because the CLI wraps away the underlying Docker stderr, a separate modern Buildx replay verifies the precise local-image limit: it tries Docker Hub's `library/vsc-dockair-workspace-...:latest` and returns `failed to resolve source metadata` / `pull access denied` / `insufficient_scope`. The final control passed in **25.387 seconds**. It certifies the positive rewrite mechanism and the observed blocker, not end-to-end CLI UID updates or a real Linux-host workflow.

The experiment ledger retains failed setup/assertion attempts as well as the successful controls:

| Experiment | Outcome and implication |
| --- | --- |
| Initial Alpine registry startup | Failed after **332.504 s** overall; the 180-second Node client deadline interrupted base-image preparation. Apple's public base image was subsequently present. This was not proof of an invalid template tag. |
| UID public-base build before builder cache preparation | Failed after **14.505 s** with gRPC `the connection is draining` while downloading large layers. UID rewriting had not started. |
| Registry retry with Apple's image cache populated | Failed after **22.687 s** with the same stream closure during builder layer downloads. Apple's image store and BuildKit's cache are separate. |
| Independent native `container build` control | `FROM mcr.microsoft.com/devcontainers/base:alpine3.22` completed through Apple's native image resolver and transferred the **197.59 MB / 55.57 MB** layers into the builder. Export completed in **2.3 s**; the task-owned tag was removed afterward. |
| Registry case after native cache preparation | Alpine template, registry Feature, digest lock and restart passed in **25.478 s**. This demonstrates the warm-cache path; cold large-image builds remain unresolved. |
| First warm UID assertion | Build/run succeeded, but the test failed after **22.190 s** because it expected GID 20 rather than the CLI script's preserved GID 1000. The assertion now accounts for existing-group collisions. |
| UID CLI error assertions | **24.891 s** and **20.252 s** runs reached the generated UID build but could not match assumed underlying stderr in the CLI's wrapped error. The final harness separates CLI-stage evidence from a direct modern Buildx replay. |
| Second-template fixture assertion | Failed after **22.494 s** after the Alpine case passed: the test assumed `../Dockerfile`, while the downloaded template specifies `Dockerfile` relative to `.devcontainer`. The fixture was corrected to the generated path. |
| Final UID control | **25.387 s**, published rewrite/home ownership passed; forced CLI UID build and direct local-image Buildx control failed as expected. |
| Final two-template registry run | **44.151 s**, both downloaded configurations built and ran with the registry Feature; frozen-lock reuse passed. |

No new root cause or transport fix is claimed for the cold build-stream failures. Builder status and memory remained healthy when sampled (about **2,037,392 KiB MemAvailable**), and the same template/Feature passed after the independent cache control. The checks do not reset, stop or reconfigure the shared builder and do not automatically warm it to hide a failed cold run.

The forwarding fixture first failed because ordinary Alpine BusyBox lacks `httpd` (`/private/tmp/dockair-ide-3QRPMs`); its guest/tag/private gateway were removed. The corrected optional fixture installs Alpine's `busybox-extras` only in the disposable guest. In `/private/tmp/dockair-ide-BsJrBJ`, Code's Ports view showed **guest localhost:8123 → local localhost:8123**, label **DockAir forwarding proof**, running `httpd` PID 47 and origin **Dev Containers**. At **21:36:20.388 Asia/Bangkok**, `forward-check ... 8123 --editor-forwarded` independently matched the unique HTTP body on guest loopback and host localhost. Docker inspection had **no published ports**, and the same container `a0ec4796471cf65b3f9d69ed79d0ab26923a0142eba3a37689467b61d1e226f0` retained its original **21:32:50.903 Asia/Bangkok** native start time. `forwarding.verifiedAt` is retained in the session manifest. This was a separate forwarding check; it did not pass or override the stricter save/reconnect baseline from task 1.

The isolated Code client, guest, build tag and private gateway were removed; ordinary Code's Default profile was restored and showed Welcome. The profile/logs/forwarding manifest remain under the temporary session directory. Native harnesses remove partial-startup guests and only image repositories matching their unique workspace hash, including `-features`/`-uid` suffixes. Public base images and shared build cache remain. Final `make check SWIFTNIO_STRICT=1` passed strict formatting and **134 enabled tests** (**157 total, 23 native skips**) in **0.558 seconds**, excluding compilation. Syntax checks passed for all three new/extended JavaScript helpers, `git diff --check` passed, and **100 local Markdown link targets** were checked. Final native inventory contained only the pre-existing running builder with its original start time, and no task-owned image tags remained. The next work is local-image/build API integration and cold build-stream diagnosis, alongside the still-unresolved IDE save/reconnect failure.

## 0.18.0 follow-up: longer IDE replay and save readiness (2026-10-04)

The longer patched replay at **2 GiB / one CPU** (`/private/tmp/dockair-ide-3RntFJ`) reproduced a pending-save failure. Terminal execution and the initial, repeat, isolated-client restart and immediate gateway-reconnect file checkpoints passed on the original native run. The fresh settled challenge initially failed its exact host-content check at **20:32:36 Bangkok time**; Code displayed a dirty marker and `Saving 'ide-proof.txt': Writing into file...`. The challenge eventually reached disk while that client status remained pending. The status later cleared before the test client was closed. This is delayed and intermittent recovery, not evidence of stable save responsiveness.

Renderer logs recorded repeated remote extension-host unresponsiveness and `Aborted onWillSaveTextDocument-event after 1750ms`, both before and after gateway restart. During the later failure, direct gateway exec remained responsive and `/proc/meminfo` reported **1,513,636 KiB MemAvailable**. Guest process inspection showed old and new VS Code server trees alive. A debugger attempt initially targeted the pre-restart gateway PID and failed because that process had exited; attachment to the current private gateway then stalled and was cancelled. No usable debugger stack or validated new root cause was obtained, and no speculative runtime change was made. The guest, generated image and private gateway were removed; proof, manifest and logs remain.

This exposes a limitation in the earlier protocol-2 five-stage result: exact disk contents prove delivery but cannot establish that Code completed its save operation. Protocol 3 now requires an explicit manual `--editor-ready` observation for every checkpoint and soak save, records `editorReady: true`, and rejects older records without it at final verification. The helper does not inspect the GUI itself. Omitting that confirmation was exercised against the pending-save run and correctly rejected. Its completion flag remains unset; the earlier passing run is retained below as historical file-delivery evidence.

The helper also implements an optional bounded soak: at least ten minutes, six spaced fresh editor challenges, two additional private-gateway restarts, and a final challenge issued after the last restart with at least 60 seconds to settle. The 2 GiB replay failed the settled baseline, so it did not enter or pass that soak. JavaScript syntax and whitespace checks passed after the helper changes.

The patched **512 MiB / one CPU** comparison (`/private/tmp/dockair-ide-G8nYLD`) retained its original native start **20:15:55.317 Bangkok time**. With manual editor-ready observations, initial, repeat and normal **Developer: Reload Window** saves passed at **20:41:05.978**, **20:42:46.201** and **20:44:41.915**. The private gateway restarted at **20:44:47.122**. The reconnect challenge reached the host file, but Code kept a dirty marker, `Writing into file...` and a reconnecting status. Renderer keepalive logs reported **128 unacknowledged messages** and about **60 seconds** without received data. `editor-failed` recorded the reconnect failure at **20:48:18.441**, with no verification flag; no settled checkpoint or soak passed.

A gateway exec control initially returned exit 0 without the expected output, so it did not establish responsiveness or provide a memory sample. A subsequent bounded comparison of gateway exec and direct Apple `container exec` both produced no output and hit their **15-second** deadlines (**15,006 / 15,008 ms**), retained in `responsiveness.json`. This repeats the earlier low-memory native-exec delay while bypassing DockAir; it is insufficient evidence for a Docker-only cause and does not prove permanent deadlock or OOM. The transport fix still addresses its independently validated burst-output loss; neither IDE failure establishes a new runtime root cause.

Both test clients were closed and ordinary helper cleanup removed both guests, generated image tags and private gateways. The ordinary Code instance was reopened in its Default profile. The cancelled debugger and its leftover debugserver child were stopped. The final native inventory contains only the pre-existing BuildKit builder; evidence remains in both session directories. JavaScript syntax, all **95** local documentation targets and `git diff --check` passed. Swift runtime source was unchanged during this follow-up; the earlier automated/native transport checks remain separate evidence. Next work is to isolate the residual client/transport/server failure before claiming a passing soak or low-memory recovery.

## 0.18.0 follow-up: exec transport investigation (2026-10-04)

| Hypothesis | Disproof / distinguishing check |
| --- | --- |
| Exec output loses bytes under a burst or temporary client pause | Replay exact framed bytes without VS Code or a native VM, then compare fast and paused readers |
| Gateway restart leaves old server children that conflict with the new server | Check child lifetime separately; a failure without restart rules out orphaned servers as a necessary cause |
| VS Code or its remote extension host independently stalls | A failing raw exec transport replay rules out a VS Code-only explanation for that failure; the IDE still needs separate confirmation |
| Guest memory pressure alone causes the symptom | Earlier 2 GiB native exec and available-memory checks already contradict a memory-only fix |

The new `execOutputSurvivesPausedReader` replay emits 8 MiB as 4 KiB stdout chunks through the real Unix-socket HTTP upgrade and Docker stream framing. A paused receiver failed in **0.373s**, receiving only **266,240 bytes**, then failed again in **0.350s** with the same byte count. This matches 65 frames: the output path uses a 64-frame dropping `AsyncThrowingStream`, and the producer does not wait for delivery. No VS Code process, restart or native VM is involved. Fast and paused reader controls both then failed in **0.368s**, again receiving 266,240 bytes; a deliberate pause and orphaned server processes are not necessary triggers. The old 4 MiB echo control does not disprove this: its producer waits for incoming stdin and pipe reads, rather than emitting a burst independently of client reads.

LLDB then stopped in the actual output callback at the overflow branch. Its continuation storage showed `bufferingOldest(64)` and the terminal `503: exec client did not consume output fast enough`; the backtrace led directly to the fixture's burst loop. This confirms the transport failure mechanism, independently of the outstanding IDE symptom.

The working-tree fix adds `ExecOutput`, a one-frame handoff that serializes stdout/stderr producers and waits for acknowledgement after the awaited socket write. Client disconnect and cancellation release a pending producer; a detached TTY keeps draining discarded output. A startup error finishes the startup notification before waiting for diagnostic delivery, avoiding a circular wait before the socket consumer starts. The regression now covers fast/paused readers and pre-start failure (four cases), exact framed bytes, exit status, closed clients and cancelled writes.

Strict formatting and all **134 enabled local tests** passed (**155** total, **21** skipped native tests), with the final test run completing in **0.604s**, excluding compilation. The native `nativeInteractiveDockerCLI` scenario passed in **10.205s**, including an 8 MiB guest burst with the receiver paused, a detached exec draining 1 MiB and writing its guest completion marker, binary stdin/EOF, resize and terminal controls. The first detach assertion expected exit 0, while Docker **29.8.2** returned 1 for a local escape; the corrected control accepts either escape code and requires guest completion. An embedded Python comment syntax error was corrected before the passing replay. `make build` refreshed the 0.18.0 executable in **75.87s**. IDE confirmation follows separately; these results alone do not establish the cause of every editor save stall.

The first patched IDE replay (`/private/tmp/dockair-ide-jhbVEw`) passed initial and idle/repeated editor saves. UI command execution was unreliable, so the reload control used a full isolated-client quit/relaunch. A fresh editor save reached both files, but the verifier rejected the guest start timestamp changing from **10:53:03.188Z** to **11:43:07.120Z**: the copied Dev Containers configuration inherited the default stop-on-client-exit behavior. This is an invalid recovery control, not evidence of lost exec bytes. The helper now sets `shutdownAction: "none"` only in its disposable IDE copy, and records full client restart as an alternative `reloadMethod`. The failed guest/image/private gateway were removed; its logs and proof remain. A new session uses fresh challenges rather than resetting the failed timestamp/checkpoints.

The fresh patched replay (`/private/tmp/dockair-ide-cfjnda`) used **VS Code 1.140.0 / Dev Containers 0.469.0**, **2 GiB / one CPU**, the Dockerfile/local Feature fixture and an isolated profile/private gateway. The integrated guest terminal produced `feature-option-ok|aarch64|ide-terminal-ok`; all five independent editor challenges reached both host and guest. The original native start remained **11:50:59.133Z** throughout.

| Checkpoint | October 4 UTC | Observation |
| --- | --- | --- |
| Initial | 12:02:57.623Z | Terminal proof and first remote-editor challenge |
| Repeat | 12:12:07.064Z | Fresh editor challenge after idle time |
| Reload | 12:37:47.452Z | Full isolated-client quit/relaunch; `shutdownAction: "none"`; unchanged guest |
| Gateway restart | 12:37:59.711Z | Only the private gateway restarted |
| Reconnect | 12:38:51.745Z | Code's **Reload Window** reconnect prompt, then a fresh editor save |
| Settled | 12:40:28.828Z | New editor challenge over 60 seconds after reconnect |
| Final verification | 12:40:47.006Z | All five records, exact host/guest content, guest server and original start time; `verified: true` |

This passes the supplied five-stage IDE workflow after the transport fix. It does not prove that every earlier IDE symptom had this cause, certify a longer soak, or resolve the earlier 512 MiB native-exec delay. The test client was closed, its guest/image/private gateway removed, and the ordinary Code instance reopened in its Default profile. The final native inventory contains only the pre-existing BuildKit builder. Session proof/logs and the auxiliary `DockAir-Verification-jhbVEw` profile remain for inspection. JavaScript syntax, all **95** local documentation targets and `git diff --check` passed. Broader Dev Containers scenarios, IDE soak/low-memory recovery and Buildx image-store integration remain next work.

## 0.18.0 follow-up: staged IDE saves (2026-10-04)

The manual IDE helper now issues separate random challenges for initial save, a repeated save after at least 60 seconds, window reload, and private-gateway restart/reconnection, and a fresh settled save at least 60 seconds after reconnect. Each checkpoint compares the exact host and guest file, confirms the workspace label and original native start timestamp, and checks for the guest VS Code server. Completion requires all five stages; attachment or a pending editor save cannot pass. Session records retain checkpoint times and failed content/guest checks. The helper does not write the proof file.

A fresh **0.18.0** gateway run with the existing **VS Code 1.140.0 / Dev Containers 0.469.0** installed pair passed terminal execution and a real remote-editor save (`/private/tmp/dockair-ide-nlUj5n`). A second fresh run at **512 MiB / one CPU** (`/private/tmp/dockair-ide-qYac7b`) passed initial, repeat and reload checkpoints at **22:42:24Z**, **23:21:32Z** and **23:27:17Z** on October 3 UTC (October 4 Bangkok). The original native guest start was **22:29:10.684Z** throughout. The private gateway restarted at **23:27:40.800Z**; VS Code requested a window reload and its subsequent editor save stayed pending. The host proof did not receive the final challenge, so the reconnect checkpoint failed.

| Differential / evidence | Result and limit |
| --- | --- |
| Ordinary window reload before gateway restart | Remote editor save and independent host/guest checks passed |
| Private gateway restart, then IDE reload | Pending file save, unresponsive pty host, management/extension-host keepalive timeouts |
| Docker exec after failure | No output during the observation interval; later collected with exit 0, so this was a delay rather than a proven permanent deadlock |
| Direct Apple container exec | Also delayed while bypassing the Docker gateway, then eventually returned exit 0; a Docker-only explanation is insufficient for that interval |
| Native resource query | Timed out after a 15-second client deadline |
| Native guest log | `vminitd` reported its 80 MiB memory-high threshold both at initial boot and after restart; this is its own cgroup, not evidence of a VM OOM kill |
| Runtime source and stack sample | Host NIO loops remained in event waits; upstream graceful stop awaits guest kill/wait calls before VM shutdown, so an unresponsive guest can also prevent ordinary removal |
| Failed-run cleanup | Ordinary removal timed out after 180 seconds. Terminating only the owned native runtime allowed the helper to remove the guest/image and stop its private gateway. The builder was preserved |

Failed-run profile, proof, native stack sample and host extension logs remain in `/private/tmp/dockair-ide-qYac7b`. The 2 GiB / one-CPU comparison (`/private/tmp/dockair-ide-NXHRIm`) kept the same native start **00:41:54.811Z** on October 4 UTC. Initial, repeat, reload and immediate reconnect saves passed at **00:45:33.908Z**, **00:51:28.371Z**, **00:52:34.784Z** and **00:55:40.432Z**. The original four-stage final check also passed at **01:01:17.666Z**. A later edit stayed pending; a subsequent fresh settled challenge failed its exact host-content check. The helper was strengthened to require this fifth stage, and the same session was extended with its new challenge; its four-stage result is retained separately and its completion flag is cleared.

Native exec remained responsive during the later 2 GiB failure, with **1,508,264 KiB MemAvailable**. Guest VS Code logs contained `Unexpected SIGPIPE` on an old management connection and a workspace-lock `EEXIST` after restart; process inspection showed both old and new server trees alive. Source tracing confirms that upstream `ManagedProcess.kill` signals a single PID, so children can survive a cancelled shell exec. That is a concrete cleanup hypothesis, not proof that orphaned servers caused the later save stall. The host renderer recorded remote-extension-host unresponsiveness. A memory-only explanation is insufficient; no speculative runtime fix was made.

The five-stage verifier correctly rejected the missing settled challenge and recorded `lastFailure.stage = settled` with no `verified` flag. JavaScript syntax, invalid-memory rejection before allocation, all **95** local documentation targets, and `git diff --check` passed. The comparison guest/image/private gateway were removed with ordinary helper cleanup; profiles, logs and proof files remain. That run's final native inventory contained only the pre-existing BuildKit builder. Full IDE restart resilience was uncertified at this point; the subsequent transport investigation and patched five-stage replay are recorded above.

## 0.18.0: Dev Containers Dockerfiles, local Features and IDE probe (2026-10-03–04)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **131 enabled local tests** (**152** total including **21** skipped opt-in native tests). The final native pair, `nativeDevContainersCLI|nativeDevContainersBuild`, passed in **10.143s** against the 0.18.0 source. The build scenario uses CLI **0.89.0**, Node **26.2.0**, Alpine **3.22**, Apple's native BuildKit and an isolated Docker configuration.

The new scenario verifies multi-stage Dockerfile context/COPY, target and build argument; a local v2 Feature's installer/options/tool/environment/metadata; Feature and configuration lifecycle commands; an existing UID 1000 user's tool execution; workspace reads; reuse and restart; and generated image cleanup. No gateway build change was required. Registry Features, forced UID-update builds, local base images and arbitrary templates remain unverified.

The manual IDE probe used the then-current **0.17.0** release gateway, **VS Code 1.140.0** (`07f806f999227108933c2e30515b26eecc1fda74`) and **Dev Containers 0.469.0** in a private profile. **Reopen in Container** reused the CLI-created guest and installed its Alpine arm64 server. A real integrated workspace terminal executed the Feature tool and `uname -m`; its host-visible proof was exactly `feature-option-ok|aarch64|ide-terminal-ok\n`. The remote editor opened the proof file. Its later save remained pending, so **sustained IDE/editor operation is not certified**. The helper's final `check` requires a separately saved `ide-editor-ok` line to avoid treating attachment alone as full IDE success.

| Experiment | Result and implication |
| --- | --- |
| First native CLI/build pair | Image-based CLI passed in 4.893s; build scenario failed in 12.259s on a Feature environment assertion against merged configuration |
| Diagnostic build replay, 4.543s | Image configuration, guest environment and Feature lifecycle metadata were present; only merged `containerEnv` omitted the baked Feature ENV |
| Corrected build replay, 6.944s | Assertions against image ENV plus guest exec passed; diagnostics removed |
| Pair after cleanup-harness changes, 9.185s | Image-based and build/local Feature scenarios passed, including restart and cleanup |
| Initial IDE terminal check | Server process and exact host-visible guest terminal output passed |
| Remote editor save | Save stayed pending; host proof retained only its terminal line; extension logged initial forwarding reconnects and `Unexpected SIGPIPE` |
| 4 MiB exec echo | All 4,194,304 bytes preserved with exit 0; a general bulk stdin/stdout failure was not reproduced |
| Guest memory/kernel check | Guest had available memory; no OOM kill appeared in its kernel log |
| IDE reopen/control refresh | Accessibility content and screenshot disagreed; some controls reported no window/invalid element. No reliable save-failure differential or gateway root cause established |
| First cleanup | Container and image removed, then duplicate bare/latest references caused a missing-image error before gateway stop |
| Corrected cleanup | Removes only unique currently listed workspace-hash tags; retry stopped the private gateway successfully |
| Full local check | A version edit initially removed `dockerAPIVersion`; restoring the constant yielded a passing full check |
| Final 0.18.0 native pair, 10.143s | Both scenarios passed; final native inventory contained only the pre-existing BuildKit builder |

`make build` succeeded in **72.46s**, refreshed `bin/dockair`, and `--version` reports **0.18.0**. The private IDE container, generated image tags and gateway were removed. IDE profile/log/proof artifacts were retained under `/private/tmp/dockair-ide-iaWm4w` for investigation. Pulled base images and BuildKit cache remain. The pre-existing builder was started for these checks; the user's ordinary gateway/context was not changed.

This initial probe led to the staged IDE follow-up recorded above; the post-reconnect stability fix and broader Buildx image-store integration remain queued. See [DEVCONTAINERS.md](DEVCONTAINERS.md) for the exact matrix and repeatable CLI/manual workflows.

## 0.17.0: Linux volume ownership (2026-10-03)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **131 enabled tests** in **0.385s**, excluding compilation. Swift Testing reported 151 tests including twenty skipped native suites. Four new contract tests cover option/size validation before allocation, real ext4 superblock/private-file creation, persisted filesystem markers and legacy schema-1 decoding, exclusive references including duplicate destinations, rollback after failed mount resolution, replaced backing rejection and concurrent container creation. The legacy shared-anonymous-volume cleanup control explicitly retains host backing.

`make check FILTER='nativeDockerLinuxVolumes|nativeTestcontainersModules|nativeDockerAutomaticRemoval|nativeDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **four native suites** in **34.350s**, excluding compilation. The new volume suite checks an empty ext4 mount, numeric `chown`/`chmod`, reading as the new owner, gateway restart while its VM stays alive, rejection of another reference while stopped, persistence after container replacement, read-only access and complete removal. The final volume test also asserts exact persisted content on the replacement VM.

The pinned PostgreSQL/Redis modules **12.1.0** now pass using their unmodified data locations on `postgres:17.6-alpine` and `redis:7.4.5-alpine`. PostgreSQL SQL create/insert/select and module snapshot/restore, plus Redis authenticated PING/SET/GET/DEL passed with Ryuk enabled. The earlier `PGDATA` and working-directory overrides were removed. Automatic anonymous-disk cleanup passed, and the existing Docker CLI test retained simultaneous writable/read-only sharing through an ordinary named host-directory volume. After adding the exact-content assertion and version bump, `nativeDockerLinuxVolumes` passed again in **6.382s**. Unrelated BuildKit, DNS, Dev Containers, sandbox and archive native suites were not rerun.

The implementation uses DockAir-owned sparse block files, not Apple's native volume registry. New anonymous mounts use journaled ext4; named mounts opt in with `type=ext4`. Existing volumes keep their backing. Disk sizes are validated before allocation, and files are synced before metadata publication. The formatter's `lost+found` is removed before the initial mount so database initialization receives an empty directory. A fixture compile error caused by throwing requests inside `async let` was corrected by constructing requests before dispatch. No database entrypoint or readiness workaround was needed in the native run. See [volume limits](LINUX_VOLUMES.md), [the database matrix](TESTCONTAINERS.md) and [the compatibility contract](COMPATIBILITY.md).

`make build` succeeded in **112.24s**, refreshed `bin/dockair`, and the executable reports **0.17.0**. All **87** local documentation links and `git diff --check` pass. The Apple Container service was stopped at the first native inventory attempt and was started for verification. The final native inventory contains only the pre-existing stopped BuildKit builder; no test workloads remain. Pulled images remain cached. No existing DockAir gateway was restarted.

The next roadmap task is broader Dev Containers builds, Features and IDE verification. Concurrent sharing of Linux-owned storage, migration of existing host-backed data, volume copy-up and resizing remain outside this release.

## 0.16.0: Buildx Docker-driver image loading (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **127 enabled tests** in **0.346s**, excluding compilation. Swift Testing reported 146 tests including nineteen skipped native suites. Eight new contract tests cover fragmented/coalesced gRPC messages, malformed protobuf and message limits, modern/legacy exporter translation with unknown-field preservation, unsupported options and concurrent session registration, worker capability adaptation, imported image IDs, connection capacity/duplicate-session release, upgrade validation before native work, stale/duplicate import completion, import acknowledgement/failure, and cancellation/disconnect drainage. Parameterized importer controls hold the native read pending and verify staging remains until completion.

`make check FILTER='nativeBuildKitSessions|nativeDockerCLI|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 SWIFTNIO_STRICT=1` passed all **three native suites** in **25.080s**, excluding compilation, using Docker CLI **29.8.0**, Buildx **0.37.1** and Apple Container **1.3.1**. The Docker-driver checks run through an isolated Docker configuration and gateway: inspect the default builder, build a fresh tagged image with `COPY` and a required secret mount, load it automatically, inspect the ID written by `--iidfile`, run it and verify exact content, use `DOCKER_BUILDKIT=1 docker build --load`, and verify exact local-export content. Existing remote local/OCI exports, HTTP image loading, explicit `--load` and `default-load=true` also pass. Docker CLI lifecycle, shared volumes, ports, classic builds and image operations, plus interactive stdin/EOF, PTYs, resize and detach/reattach pass alongside them. Unrelated Testcontainers, Dev Containers, DNS, sandbox and stopped-archive native suites were not rerun.

The integration ledger exposed two contract mismatches:

| Reproduction | Evidence and correction |
| --- | --- |
| Default Docker-driver build rejected `prefer-image-digest`. | Buildx interprets the native worker's snapshotter label as Docker-engine containerd-store support. Filtering that label on the Docker endpoint prevents unsupported capability selection and default attestations; the separate remote endpoint remains transparent. The full Docker-driver context/secret and default/explicit image-load scenario then passed. |
| `--iidfile` output could not be inspected, first with the config digest and then the exporter manifest digest. | Buildx prefers `containerimage.config.digest`, while Apple's importer can wrap the exported manifest in a new index. The adapter now reads back the imported native descriptor before acknowledging the file transfer, returns that descriptor/ID in SolveResponse, and omits the classic config-ID alias. Native inspection of the exact iidfile value passes. |

Image imports share the existing 512 MiB encoded/expanded/repacked bounds, tar validation and five-minute repack/import deadlines. A native failure cannot become a successful build, and stale completion tokens cannot publish into a reused session. Native calls that ignore cancellation still delay cleanup; imported tags are not rolled back on disconnect. The adapter does not synchronize Apple's stored images back into BuildKit for `FROM`, implement legacy builder-v2 REST builds, or advertise engine containerd-store features. See the [BuildKit matrix](BUILDKIT.md) and [compatibility contract](COMPATIBILITY.md).

`make build` succeeded in **31.00s**, refreshed `bin/dockair`, and the executable reports **0.16.0**. The final native inventory contains only Apple's BuildKit builder; no test workloads remain. Strict formatting, local documentation links and `git diff --check` pass. Pulled images and builder cache remain. The existing user gateway was not restarted; restart it to load the new binary.

The next roadmap task is Linux volume ownership semantics for default database images, followed by broader Dev Containers verification.

## 0.15.0: database modules and Dev Containers (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **119 enabled tests** in **0.329s**, excluding compilation. Swift Testing reported 138 tests including nineteen skipped native suites. Two new local tests cover cached read-only/read-write workspace binds, retained source/access/configuration, and rejection of unsupported consistency values/types before native resource creation.

`make check FILTER='nativeTestcontainersModules|nativeDevContainersCLI|nativeTestcontainersNode|nativeTestcontainersRyuk|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 DOCKAIR_TEST_DEVCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **five native suites** in **20.131s**, excluding compilation. The new database and Dev Containers suites passed alongside existing pre-start injection, explicit/concurrent automatic TCP/UDP, HTTP readiness, UDP echo, exec and explicit-cleanup checks; Ryuk normal-exit/SIGKILL cleanup and interactive Docker stdin/EOF, terminal resize, detach/reattach and exec also passed. Unrelated native BuildKit, DNS, Compose, sandbox and archive suites were not rerun.

The pinned client versions are **Testcontainers 12.1.0**, its PostgreSQL/Redis modules **12.1.0**, **pg 8.23.0**, **redis 6.2.1**, **Dev Containers CLI 0.89.0**, and **Node 26.2.0**. The database images are `postgres:17.6-alpine` and `redis:7.4.5-alpine`; the Dev Containers image is `alpine:3.22`. Dependencies are test-only, installed with lifecycle scripts disabled and locked in their example directories. Sandboxed npm queries failed DNS resolution; the authorized network retry and installs succeeded.

The reproduction ledger separates gateway behavior from client/test configuration:

| Run | Observation and consequence |
| --- | --- |
| Initial native pair, 15.732s | Dev Containers failed in 1.213s because the default workspace bind sends `Consistency: cached`. Database startup returned HTTP 409 from a readiness exec after the process exited. |
| Explicit workspace bind without a cache hint; Testcontainers debug logging, 5.144s | Dev Containers completed its real operations but exposed a test assertion error: `postStartCommand` runs twice across initial start/reuse/restart, not three times. Database guest logs showed `chmod`/`chown: Operation not permitted` at PostgreSQL's default data directory and Redis's working directory. Both failures precede readiness, ruling out a host-port or health-check translation fix. |
| Guest-local database paths and corrected lifecycle assertion, 7.621s | Both suites passed. PostgreSQL keeps data at `/var/lib/postgresql/dockair-data`; Redis uses `/tmp`. Default module readiness is retained. SQL create/insert/select, snapshot/restore, authenticated Redis PING/SET/GET/DEL, and all Dev Containers workspace/exec/restart checks passed. |
| Default cached workspace bind restored after validation change, debug logging removed, 7.222s | Both native suites passed again. Local bind tests exposed a fixture assertion comparing `/private/tmp` with Foundation's canonical `/tmp` spelling; the assertion now compares resolved paths. |
| Full local suite | All 119 enabled tests passed after that assertion correction and the version update. |

Swift formatting issues in the initial test additions were corrected before their respective test runs. The failed requests cross Node, Docker CLI/HTTP and native XPC process boundaries, so diagnosis used the exact client request, gateway source validation, pinned client source and guest logs. The cache-hint omission was the Dev Containers differential; moving only database data locations was the storage differential. No native-volume change or database readiness workaround was introduced.

The shipped Dev Containers change accepts only the advisory `cached` hint on structured bind mounts, using the existing VirtioFS implementation. Other nonempty consistency values and hints on volumes remain unsupported. The database recipes are disposable: their default image volumes still exist but are unused and removed during cleanup. Full Linux ownership semantics for persistent volumes, arbitrary modules, Dev Containers builds/Features and IDE attachment remain open. See [Testcontainers settings](TESTCONTAINERS.md) and [Dev Containers coverage](DEVCONTAINERS.md).

`make build` succeeded in **29.60s**, refreshed `bin/dockair`, and the executable reports **0.15.0**. The final native inventory contained only the pre-existing BuildKit builder; no test workloads or reapers remain. Strict formatting, documentation local-link checks and `git diff --check` pass. Pulled images remain cached. The existing user gateway was not restarted; restart it to load the new binary. The next roadmap item is Buildx Docker-driver integration.

## 0.14.0: Ryuk cleanup and automatic removal (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **117 enabled tests** in **0.322s**, excluding compilation. Swift Testing reported 134 tests including seventeen skipped native suites. Seven new local tests cover restart-policy rejection with `AutoRemove`, retaining never-started containers, waiting for native teardown, registered exit-result lifetime, recovery after gateway shutdown, replaced-owner rejection, state-save failure after native deletion, anonymous-volume rollback/retry and shared-volume preservation, and Testcontainers' `tail=-1` form. Existing exit-observation tests now check retirement without discarding results held by live responses.

`make check FILTER='nativeDockerAutomaticRemoval|nativeTestcontainersRyuk|nativeTestcontainersNode|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **four native suites** in **17.491s**, excluding compilation. The Ryuk suite exercises Node.js **Testcontainers 12.1.0** and **Ryuk 0.14.0** after both normal client exit and SIGKILL, with a two-second reconnection timeout. It verifies removal of two session-labeled workloads, a volume mounted by one of them, an unused labeled network and Ryuk itself. Unrelated container, volume and network controls survive. The Docker CLI's foreground `run --rm` retains exact output and exit **17**, waits for removal, and leaves no container or anonymous volume. The existing Testcontainers scenario passes pre-start injection, explicit/concurrent automatic TCP/UDP, HTTP readiness, UDP echo, exec and explicit cleanup; the interactive suite passes stdin/EOF, output/status, PTYs, resize, detach/reattach and exec controls. Unrelated native BuildKit, DNS, Compose, sandbox and archive suites were not rerun.

The integration ledger identified three contract gaps:

| Reproduction | Evidence and correction |
| --- | --- |
| The initial Ryuk run returned `501` before creation. | The pinned Node client sets `HostConfig.AutoRemove=true`. DockAir now accepts it without a restart policy and reconciles removal after exit/teardown. Native socket forwarding already existed in the pinned runtime. |
| Ryuk started, but log readiness reported an ended stream. | A repeat with Testcontainers debug logging showed HTTP `400` for `tail=-1`; the VM had started successfully. This form now selects all logs. Both normal-exit and SIGKILL cleanup then passed, first with debug logging and again with it removed. |
| The `docker run --rm` control printed its output but returned `125`. | Docker requested `/wait?condition=removed`. Removal waits now register before start and retain the known exit result through metadata deletion; the same control returns `17`. |

The initial native harness had two Swift fixture-construction mistakes, corrected before its first runtime reproduction. Debug instrumentation is removed. Automatic removal stays in the gateway so normal containers retain observable logs/status until cleanup. Named volumes remain; shared anonymous volumes remain while referenced. Failed persistence retains metadata for retry. A gateway outage delays automatic removal and can exhaust Ryuk's separate API retries, so keep DockAir available during reaper cleanup. Custom Ryuk images, labeled built-image cleanup, broad modules and Dev Containers remain unverified. See [the current matrix](TESTCONTAINERS.md).

A final focused Ryuk run passed in **12.960s** after tightening the child-exit assertion to exact statuses **0** for normal exit and **137** for SIGKILL. `make build` succeeded in **21.70s**, refreshed `bin/dockair`, and the executable reports **0.14.0**. The final native inventory contained only the pre-existing BuildKit builder; test workloads and reapers were removed. Strict formatting and `git diff --check` pass. Pulled images remain cached. The existing user gateway was not restarted; restart it to load this version.

## 0.13.0: pre-start and stopped-container archives (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **110 enabled tests** in **0.321s**, excluding compilation. Swift Testing reported 125 tests including fifteen skipped native suites. Nine new local tests cover APFS clone isolation and guarded publication; symlink, hardlink and replaced-inode rejection; complete initial-bundle publication without changing the image snapshot; changed bundle/configuration rejection; mounted/generated path restrictions; read-only upload rejection before helper creation; path-stat headers and helper command paths; cleanup on invalid input, import/cleanup/commit failures; and cancellation that keeps deletion serialized until helper shutdown finishes.

`make check FILTER='nativeStoppedContainerArchives|nativeDockerArchiveCopy|nativeTestcontainersNode' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **three native suites** in **19.106s**, excluding compilation. Real Docker CLI checks read the image before first start, reject a malformed upload without changing created state, upload/download exact pre-start content, run the original command with exit **23**, copy after exit, preserve Docker state and logs, reject a stopped symlink source, and run again with the new content. The existing archive suite retains its 2 MiB binary, metadata, literal-filename, directory and rejection controls and now also downloads after stop. Testcontainers **12.1.0** retains explicit and concurrent automatic TCP/UDP ports, HTTP readiness, UDP echo, exec and post-start copying; each entrypoint now asserts its injected file before opening sockets. All helpers, workloads and staging are checked for cleanup. Unrelated native BuildKit, DNS, Compose, sandbox and terminal suites were not rerun.

The native reproduction first failed because a newly created Apple container has no `config.json` or rootfs bundle until bootstrap. Source tracing confirmed that it stores only `runtime-configuration.json` and references a shared image snapshot. Initial archive reads now clone that snapshot; successful uploads stage a complete bundle and exchange directories only after helper shutdown. The next control rejected the native configuration because Foundation distinguished a directory URL with a trailing slash; normalized filesystem-path comparison fixed that mismatch without relaxing filesystem-type checks. The complete pre-start/exited workflow then passed, and failed-publication controls preserve both the target and shared image. Local fixture compile errors were corrected before verification.

Stopped archives require same-volume APFS cloning and exclude mounted/generated paths. They never bootstrap the target, avoiding upstream log truncation and stale runtime-client cleanup for a bootstrapped-only stopped snapshot. Independent helper cleanup is awaited before guarded publication; native state checks and host filesystem replacement are not a transaction against external Apple CLI mutations. Crash recovery of helper/staging leftovers is not implemented. See [archive limits](COMPATIBILITY.md) and [the implementation](IMPLEMENTATION.md). Cleanup-helper support is the next Testcontainers milestone.

`make build` succeeded in **33.16s** and refreshed `bin/dockair`; its version command reports **0.13.0**. Final strict formatting and `git diff --check` pass. The native listing contains only the pre-existing BuildKit builder, with no test workloads or archive helpers. Pulled images remain cached. The existing user gateway was not restarted and must be restarted to load the new executable.

## 0.12.0: automatic host ports (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **101 enabled tests** in **0.332s**, excluding compilation. Swift Testing reported 115 tests including fourteen skipped native suites. Seven new local tests cover dynamic request forms, `PublishAllPorts` and inherited exposures, malformed/unsupported input before resource creation, the 64-binding limit, TCP/UDP socket conflicts, existing native and persisted reservations, bounded exhaustion with rollback, eight concurrent creates, persisted inspection, deletion and failed-start stability. Suspended native creation verifies that probes remain held until completion and close after success, native failure, cancellation and state-save failure.

`make check FILTER='nativeDockerCLI|nativeDockerAutomaticPorts|nativeTestcontainersNode' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **three native suites** in **14.441s**, excluding compilation. The new Docker CLI suite verifies `-P` with TCP/UDP exposures and loopback `-p 127.0.0.1::8080`, actual native configuration, `docker port`, exact HTTP responses, forwarding while the gateway is stopped, inspection after gateway recovery and unchanged ports after VM stop/start. The Testcontainers 12.1.0 scenario retains its explicit-port control and adds two concurrent dynamic TCP/UDP services, exact HTTP and UDP echo, exec streams/status, post-start copying and explicit cleanup. The existing native CLI suite also passed its lifecycle, images, networks, shared-volume and explicit-port checks. Optional builds were disabled; unrelated native BuildKit, DNS, Compose, sandbox, archive and terminal suites were not rerun.

Verification corrections were confined to the new tests. Inspection includes the fixture image's unpublished `80/tcp: null` entry; assertions now compare requested mappings and separately check that inherited exposure. The initial CLI workload exited 127 because Alpine did not include `httpd`; guest state/logs identified this after both URLSession and curl failed to connect. Switching to Python's HTTP server made the same CLI lifecycle scenario pass. One immediate socket rebind failed only in the concurrent full suite; the isolated four-mode cleanup test passed. The test now allows up to 200ms for rebind, accommodating transient descriptor copies during concurrent subprocess startup while still failing persistent retention.

Automatic ports are selected at creation from 49152–65535 and retained in schema-1 container configuration. Temporary probes close before Apple's later startup bind, so an external process can still take a selected or stopped port; native start reports the conflict and DockAir preserves the mapping. This is not atomic host-wide allocation. See [the compatibility contract](COMPATIBILITY.md) for search limits and recovery. Pre-start/stopped file transfer and cleanup-helper support remain the next Testcontainers tasks.

`make build` succeeded in **28.09s** and refreshed `bin/dockair`; its version command reports **0.12.0**. A final native listing confirmed no remaining `dockair-autoports-` or `dockair-testcontainers-` workloads. Test gateways and temporary resources were cleaned up; pulled images remain cached. The existing user gateway was not restarted and must be restarted to load the new executable.

## 0.11.0: Node.js Testcontainers compatibility (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **94 enabled tests** in **0.331s**, excluding compilation. Swift Testing reported 107 tests including thirteen skipped native suites. Four new local tests cover Dockerode's duplicated create query options, rejection of conflicting/malformed copies, exec transport hints without changing guest stdin attachment, and wildcard addresses in port inspection. The binary transport test now checks both HTTP 101 and HTTP 200, TTY and framed output, and stdin half-close. Early stdin remains covered for Upgrade requests; legacy clients wait for response headers before sending raw input. HTTP shutdown coverage includes legacy raw attachments.

`make check FILTER='dockerode|inspectedPortBindings|upgradedSocket|shutdownClosesIdle|nativeTestcontainersNode' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **seven selected tests** in **4.529s**, excluding compilation. The native test uses **Testcontainers 12.1.0**, **Node 26.2.0**, Apple Container **1.3.1**, and a private Docker HTTP gateway. It checks explicit ports, exact HTTP readiness/content, environment/resource settings, separate exec streams and exit code 7, file copying after startup, and explicit stop/removal. The client verifies its selected socket and DockAir runtime before creating resources. `npm ci --offline --ignore-scripts` also succeeded against the new dependency lock using the populated test cache.

`make test FILTER='nativeDockerCLI|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container SWIFTNIO_STRICT=1` passed both existing native suites in **10.846s**, excluding compilation. These verify the Docker CLI's Upgrade path, foreground output/status, binary stdin/EOF, PTYs, resize, detach/reattach, interactive and ordinary exec, image operations, shared volumes, lifecycle and published HTTP ports. Optional Dockerfile builds were disabled; unrelated native BuildKit, DNS, Compose, sandbox and archive suites were not rerun.

`make build` succeeded in **31.35s** and refreshed `bin/dockair`; its version command reports **0.11.0**. The existing user gateway was not restarted. A final native listing found no remaining `dockair-testcontainers-` workloads, including those from failed reproductions.

The integration exposed four boundary mismatches, each retained in the reproduction sequence:

| Observation | Control and correction |
| --- | --- |
| Creation returned `501 option name` before native creation. | An ordinary create succeeded while the same request with echoed `name`/`platform` failed. Dockerode serializes its options into both query and body. Matching string echoes are now removed before validation; conflicts remain errors. |
| After that correction, the VM started but Testcontainers could not select a host port. | Explicit IPv4 inspection worked; omitted/empty addresses failed despite native publishing already using `0.0.0.0`. Inspection now reports that actual default. |
| HTTP readiness then passed, but exec returned `501 option stdin`. | Dockerode uses the lowercase field as a transport hint. Boolean `stdin`/`hijack` are accepted without changing the creation-time `AttachStdin`; malformed values and detached exec remain rejected. |
| After validation passed, Node exited with an unsettled exec promise. | Dockerode only registers an Upgrade callback when requesting Upgrade. DockAir's unconditional 101 bypassed its normal response callback. Raw replies now select 101 or 200 from the request, matching Docker's handshake. Both transport controls and the complete native workflow pass. |

The native harness owns cleanup when client startup fails before returning a handle; successful Testcontainers stop/removal leaves its gateway store empty. The user's gateway, Docker context and default builder were not changed. This is the [explicit-port Node.js workflow](TESTCONTAINERS.md), with Ryuk disabled. Dynamic ports, pre-start/stopped copying, automatic cleanup helpers, other language clients, general modules and Dev Containers remain open.

## 0.10.0: Buildx image loading (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **90 enabled tests** in **0.306s**, excluding compilation. Swift Testing reported 102 tests including twelve skipped native suites. Four new local tests cover invalid/unsupported OCI layouts and query options, abandonment before import, the real Docker CLI loading a 2 MiB blob through the versioned HTTP route, gzip/quiet behavior, canonical archive preservation, streamed native errors, and staging lifetime during shutdown with and without an already-disconnected client. The shutdown fixture deliberately ignores cancellation and reads the archive only after release.

`make check FILTER='imageLoad|nativeBuildKitSessions' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 SWIFTNIO_STRICT=1` passed all **five selected tests** in **8.367s**, excluding compilation. The native test uses Docker CLI **29.8.0**, Buildx **v0.37.1**, Apple Container **1.3.1**, a private Docker HTTP gateway and a separate BuildKit proxy. It retains no-cache context/secret and exact local-export coverage, loads an OCI export through `docker image load`, and verifies both explicit Buildx `--load` and remote-driver `default-load=true` with default provenance settings. Each loaded Alpine build runs as a real container and returns the expected context-derived file content.

`make build` succeeded in **31.09s** and refreshed `bin/dockair`; `bin/dockair --version` reports **0.10.0**. The existing user gateway was not restarted and must be restarted to load the new image-load route.

Temporary containers, imported tags, Docker configuration, builder registrations and both test gateways are cleaned up. Apple's shared builder/cache remain available; the user's Docker context and default builder were not changed. Imports are limited to OCI-layout archives, including BuildKit's Docker-export format. Legacy Docker archives without an OCI layout, Docker-driver integration, stopped-container copy and general Testcontainers/Dev Containers compatibility remain open. Unrelated native DNS, Compose, sandbox, terminal and archive suites were not rerun in this milestone.

## 0.9.0: native BuildKit remote sessions (2026-09-14)

`make check` passed strict formatting and all **86 enabled tests** in **0.301s**, excluding compilation. Swift Testing reported 98 tests including twelve skipped native suites. Four new local tests cover builder readiness without starting/reconfiguring it, twelve binary sessions using four concurrent clients (more than 2 MiB each, including stdin half-close and stderr isolation), the 32-connection limit, and shutdown drainage while exec startup is suspended, with and without a disconnected client.

`make check FILTER='buildKit|nativeBuildKit' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 SWIFTNIO_STRICT=1` passed all **five selected tests** in **3.360s**, excluding compilation. The native test uses Buildx **v0.37.1**, an isolated Docker configuration, and Apple's shared builder. It verifies remote inspection; a no-cache Alpine build with context `COPY` and a required secret mount; exact local-export content; OCI export; native `container image load`; and inspection of the unique requested image tag. It removes the imported tag and temporary builder registration and stops its proxy, leaving Apple's builder/cache available.

The first concurrent byte-stream test stalled before reading input. A repeat reproduced it; the real native Buildx test passed. macOS denied debugger attachment, so temporary lifecycle-only probes traced the discrepancy: the bridge started before the accepted channel was active, and logging changed the timing enough to make all transfers pass. NIO can replace selector interests during registration after an early manual read, and `autoRead=false` prevents a replacement read. Starting the bridge in `channelActive` resolved the stall; the twelve-session test, shutdown cases, full local suite and native Buildx tests all passed afterward. Diagnostic probes were removed.

`make build` succeeded in **20.31s** and refreshed `bin/dockair`; `bin/dockair --version` reports **0.9.0**. The `buildkit --help` command exposes the separate socket option. No user Docker context or default Buildx builder was changed. The Apple Container service and its builder were started for native verification; the proxy itself requires an already-running builder.

The new endpoint supports Buildx's remote driver. Docker-driver sessions, automatic image loading/`--load`, stopped-container copy and general Testcontainers/Dev Containers compatibility remain open. Bootstrap-only stopped-container copying was source-investigated but not enabled because the pinned upstream path truncates logs and has incomplete cleanup for an already-stopped snapshot. Unrelated native DNS, Compose, sandbox, terminal and archive suites were not rerun in this milestone.

## 0.8.0: running-container archive transfer (2026-09-13)

`make check` passed strict formatting and all **82 enabled tests** in **0.286s**, excluding compilation. Swift Testing reported 93 total tests, including eleven skipped native tests. Six new fixture/contract tests cover path-stat encoding, literal paths, ownership checks, unsupported and malformed archives, canonical repacking without destination-root metadata, resource cleanup when a download response is abandoned, and explicit guest/missing/stopped-container errors.

`make test FILTER=nativeDockerArchiveCopy DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` passed in **4.139s**, excluding compilation, against Apple Container 1.3.1 using Alpine and the real Docker CLI. It copies a 2 MiB binary payload in both directions, preserves mode `0751` and a fixed modification time, keeps `/tmp` at mode `1777`, copies nested directories, handles `/.` directory contents and filenames containing quotes and shell syntax, and rejects missing sources, directory/file replacement, symlinks and stopped-container transfers. Direct API uploads additionally verify `noOverwriteDirNonDir` and existing symlink-ancestor rejection inside guest preflight. The workload runs as UID 1000 while archive helpers explicitly use guest root. Temporary containers and staging directories are cleaned up.

The first native upload stalled in the guest manifest reader. Repeating outside the sandbox reproduced the same failure. Guest process inspection located the wait in the preflight shell, and a focused macOS reproduction showed `FileHandle.readabilityHandler` delivering regular-file bytes without an EOF event; the pipe control delivered both bytes and EOF. Archive stdin now uses the existing cancellable `ConsoleSession` pipe. The complete native round-trip suite then passed in **3.839s**, excluding compilation.

`make build` succeeded in **30.38s** and refreshed `bin/dockair`; `bin/dockair --version` reports **0.8.0**. The existing user gateway was not restarted and must be restarted to load the updated executable.

BuildKit sessions, stopped-container copy, utility-free images, and general Testcontainers/Dev Containers compatibility remain unverified and unsupported. This follow-up does not rerun unrelated native DNS, Compose, stress or sandbox suites.

## Lifecycle cleanup follow-up (2026-09-12)

The initial three regression tests failed against 0.7.0: deleting a container retained its pending exec session and console, exec start accepted replaced native ownership, and superseded exit results remained reachable after deletion. The same tests pass after the cleanup changes.

Eight tests in `LifecycleCleanupTests.swift` now cover deleted-container name reuse, a delayed HTTP upgrade after deletion, ownership changes before and after exec-start acceptance, cancellation and drainage of running execs, cancellation during an unresponsive native startup, waiter retention across 1,000 later runs, first-start binding for future waiters, and release when a wait response is abandoned. Ownership restoration provides the positive execution control; existing observation-recovery tests verify that reconnect still clears an interrupted wait.

`make check` passed strict formatting and all 76 enabled tests in 0.288s, excluding compilation. Swift Testing reported 86 total tests, including ten skipped native tests.

`make test FILTER='nativeDockerCLI|nativeInteractiveDockerCLI|nativeGatewayRestartRecovery|nativeSupervisionAndCompose|nativeExitObservationSurvivesDelayedConsumer' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container SWIFTNIO_STRICT=1` passed all five selected native suites in 22.139s, excluding compilation, against the running Apple Container 1.3.1 service. This checks real Docker exec streams and TTYs, gateway recovery, Compose and restart-policy waits, health transitions, and delayed consumption of short-lived exit results. Native suites cleaned up their temporary workloads; the existing user gateway was not restarted. Optional Dockerfile builds and the four-gateway stress suite were not enabled for this follow-up.

`make build` succeeded in 19.83s and refreshed `bin/dockair`. A running gateway must be restarted to load the updated executable.

## 0.7.0: multiple networks and caller-scoped DNS

Verified on **2026-09-11** with Docker CLI **29.8.0**, Compose **5.5.1**, Apple Container **1.3.1**, and the same host/toolchain as 0.6.0 below.

The final `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_STRESS=1` passes strict formatting and **all 78 tests** in **74.400s**, excluding compilation. This includes **ten native suites**, both Dockerfile builds and all **48 immediate-exit guests**. The multi-network suite passes in **74.400s**, the existing DNS/Compose suite in **74.145s**, supervision/Compose in **63.489s**, terminal coverage in **39.312s**, and gateway recovery in **35.486s**. No SwiftNIO late-shutdown diagnostic occurred. Two transient helper-readiness timeouts recovered before their DNS suites passed.

`make build` succeeds in **21.18s** and `bin/dockair --version` reports **0.7.0**. The existing user gateway was not restarted.

The focused `make check FILTER='nativeMultipleNetworks|multipleNetwork|serviceDiscovery' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` run passes all **eight tests** in **30.800s**, excluding compilation. The new native suite passes in **30.799s**.

- The [multiple-network Compose example](../examples/compose-multinet/README.md) starts two HTTP services on separate networks and a client attached to both. Client health reaches both endpoint aliases; each single-network service receives NXDOMAIN for the other service's alias. A shared alias returns both addresses to the dual-network client and only the local address to a single-network caller.
- Inspection matches both native attachments. Repeated `compose up` keeps workload IDs; helper restart, gateway recovery, Compose stop/start and down pass. Resolver files and helpers are removed with their owned resources.
- A separate workload starts with **four distinct native network interfaces**. A request for five endpoints is rejected before creating workload or helper resources or changing persisted state.
- Fixture checks cover names and full network IDs, explicit and deterministic default primary selection, endpoint aliases, duplicate and mismatched references, mixed managed/built-in networks, replaced secondary-network ownership, and in-use network deletion. DNS checks reject incomplete, replaced or ambiguous memberships from combined views.
- `docker network connect` and `disconnect` return explicit `501` errors without changing attachments. Apple Container 1.3.1's public client exposes attachment configuration at creation but no attachment-update operation; changing the list requires recreation.

The initial eight-interface boundary test failed during native bootstrap with `VZErrorDomain Code=2`: the number of network devices exceeded the supported maximum. A direct native control, without managed DNS or Compose, repeated that failure at eight and five interfaces; three and four started successfully with matching inspected counts. The controls completed in **3.205s** and removed their resources. DockAir now caps creation at four, the verified boundary for this runtime. The failure reaches `VZVirtualMachineInstance.toVZ`, which maps each attachment to a network device before calling `validate()`. Apple's [network-device documentation](https://developer.apple.com/documentation/virtualization/vznetworkdevice) requires validation against host capabilities; the public SDK does not expose a network-device-count limit getter.

The new DNS behavior uses CoreDNS source-address views, with one helper per network selected as a workload's primary. Discovery scopes do not enforce network traffic isolation, and updates retain the existing convergence and offline limits. See [SERVICE_DNS.md](SERVICE_DNS.md) and the [Compose matrix](COMPOSE.md).

## 0.6.2: health timeouts and terminal timing

Investigated on **2026-09-11**, using Docker CLI **29.8.0** (build `88096ef005`), Apple Container **1.3.1** and the same host/toolchain as 0.6.0 below.

The final **0.6.2** `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_STRESS=1` passes strict formatting and **all 74 tests** in **73.023s**, excluding compilation. This includes **nine native suites**, both Dockerfile builds and all **48 immediate-exit guests**. The terminal suite passes in **34.936s**, supervision/Compose in **62.020s**, and recovery in **32.423s**. No SwiftNIO late-shutdown diagnostic occurred. One transient DNS helper-readiness timeout recovered before its suite passed.

`make build` succeeds in **43.34s** and `bin/dockair --version` reports **0.6.2**.

DockAir previously charged native exec setup and launch against `Healthcheck.Timeout`. A fixture with **200ms startup**, an immediately successful command and a **50ms probe timeout** failed in **0.058s**, cancelling the exec before it started. The existing execution-timeout control passed. This reproduces a timing-contract error independently of native VM load or health filtering.

Health checks now use a separate **30s exec-start deadline**, then measure the configured command timeout from the runtime's started notification using a monotonic clock. This follows [Docker's health-check implementation](https://github.com/moby/moby/blob/v28.5.2/daemon/health.go#L99-L120). Startup timeout, command timeout and external cancellation all await exec cleanup. The startup budget is distinct from `StartPeriod`, which still controls failure accounting. The delayed-start regression passes in **0.215s**; focused checks also cover startup timeout, cancellation in both phases, bounded output and command timeout.

The original terminal failure was reproduced by temporarily holding the initial **24×80 resize HTTP response for three seconds**. Docker's [`MonitorTtySize`](https://github.com/docker/cli/blob/master/cli/command/container/tty.go) sends that initial request before subscribing to `SIGWINCH`; a prompt can already be visible during this gap. The harness changed its host PTY to **37×111** and sent its only notification before the subscription existed.

| Terminal experiment | Result |
| --- | --- |
| Twenty alternating resizes without injected delay | Passes in 9.995s |
| Held initial response, original notification behavior | Fails in 20.733s with the same cursor-query/wrapped-command/resize-marker timeout as 0.6.1 |
| Guest inspection after failure | Both `/dev/pts/0` and `/dev/console` remain 24×80; the shell is executing its size-wait loop |
| Same held response, repeat notification until guest acknowledgment | Passes in 21.427s, retaining the original 15s acknowledgment deadline |

The guest evidence rules out corrupted shell input in the controlled failure. The harness now repeats `SIGWINCH` while awaiting the size marker and exercises three alternating sizes. The same handling covers interactive exec. Cursor-position queries remain unanswered; they were a symptom in the recorded output, not the cause of this reproduction. Guest process and PTY-size diagnostics accompany future terminal timeouts. The temporary response delay was removed; no terminal runtime behavior changed. Docker clients can still miss a window change during their initial resize; another window change sends a fresh notification.

The initial unmodified full stress run passed all 71 tests in 78.834s, and a focused supervision/terminal/stress run passed in 39.702s. An earlier complete run after the health fix also passed all **74 tests** in **71.397s**, with the examples' original one-second health timeouts. Native health failures did not recur during this investigation: the fixture proves the timeout mismatch, but does not establish that every historical unhealthy result had that cause.

## 0.6.1: early exit observation and native timing coverage

Investigated on **2026-09-10–11**, using the same host and runtime versions as 0.6.0 below.

The standard native-enabled `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` passes strict formatting and **70 executed tests**, including **eight native suites** and both Dockerfile builds, in **45.654 seconds** excluding compilation. Swift Testing reports 71 registered tests with the extra stress test skipped. No SwiftNIO late-shutdown diagnostic occurred.

The final focused check on **2026-09-11**, selecting `native(ConcurrentShortRuns|ExitObservationSurvivesDelayedConsumer)` with the native and stress opt-ins, passes all **48 immediate-exit runs** plus the delayed-consumer regression in **32.538 seconds**. `make build` succeeds; `bin/dockair --version` reports **0.6.1**.

Concurrent stress reproduced the short-run Docker wait EOF. The captured native state was `stopped`, with no saved exit code and an observation error of `no runtime client exists: container is stopped`. DockAir previously registered its native wait only after start, terminal setup, inspection and metadata persistence. Apple can tear down the runtime during that gap, leaving no client from which to obtain the exit code.

The adapter now submits the native wait before start on the same dedicated XPC connection and retains the reply for later consumers. Container starts, exec and sandbox execution share this path. Recovered runs submit observation when their process handle is acquired. Cancelling or dropping observation closes only its connection; it does not kill the guest. No exit status is inferred from a stopped snapshot.

`nativeExitObservationSurvivesDelayedConsumer` makes the failure deterministic by withholding consumption until Apple's snapshot reports the VM stopped. It failed before the fix with the same native error in 2.976s, then passed in 2.883s, returning **37** twice from the retained result. The concurrent stress test also passed all 48 immediate exits after the fix. Existing gateway recovery checks cover graceful shutdown and SIGKILL while a TTY remains alive.

The two-second sandbox test incorrectly required guest output before timeout. Its budget covers image preparation, VM creation, bootstrap and process start. Pre-pulling an image does not bound those native operations. The existing cancellation path can therefore correctly return `DeadlineExceeded` without delivering output.

| Experiment | Result |
| --- | --- |
| Original complete concurrent suite | Reproduced the missing-marker assertion; all other tests, including both builds, passed |
| Isolated sandbox with temporary phase timing | Process start returned at 0.624s, complete marker arrived at 0.634s, deadline returned at 2.144s; cancellation and cleanup passed |
| Concurrent suite plus 48 immediate-exit guests, same phase timing | Process start returned at 2.815s with cancellation already set; deadline returned at 5.594s after cancellation work. The missing-marker assertion reproduced |
| Separate ready-then-cancel sandbox under that load | Complete marker arrived at 5.311s; explicit cancellation and cleanup passed |
| Four independent gateways, twelve immediate exits each | All 48 runs returned the expected 0, 7 or 23 through Docker wait and inspection, retained their output, and were removed |

macOS denied debugger attachment, so phase timing and the native source path supplied the differential. The cancelled start path intentionally skips output pumping and kills the guest. The timing probes were removed after identifying the test assumption. The deadline check now permits expiration during startup and verifies cleanup immediately afterward. A separate check still requires guest readiness before cancellation; it accumulates output across callback boundaries.

`nativeConcurrentShortRuns` retains the bounded opt-in stress regression with native-state and observation-failure diagnostics. Run it alone, or alongside the complete concurrent suite:

```sh
make check FILTER=nativeConcurrentShortRuns \
  DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_STRESS=1

make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container \
  DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_STRESS=1
```

The stress test starts four independent private gateways and up to four additional workload VMs concurrently. Each case removes its resources; pulled images remain cached. It is disabled unless both native runtime and stress opt-ins are supplied. These observations establish no fixed startup or cleanup latency guarantee.

The combined full-suite-plus-stress configuration is **not a clean verification gate yet**. Two post-fix runs passed all **96 short-run cases**, but one failed the existing Compose worker health dependency and the other timed out waiting for the terminal harness's resize marker. A pre-fix stress run also observed a healthy-filter assertion change after an earlier healthy inspection. Their causes remain unconfirmed; no health or terminal fix is claimed. Probe-history diagnostics now accompany supervision failures. The normal full suite passes with the original health and terminal settings. These additional load-sensitive checks remain a follow-up investigation.

The follow-up investigation and changes are recorded in **0.6.2** above.

## 0.6.0: service DNS and network aliases

Verified on **2026-09-10** with Apple Container **1.3.1**, Docker CLI **29.8.0**, Compose **5.5.1**, macOS **26.6.2** and Xcode Swift **6.3.3**. The complete `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` run passes strict formatting and **69 Swift tests**, including **seven native suites** and both Dockerfile builds, in **43.632 seconds** excluding compilation after the final mount-path correction. No SwiftNIO late-shutdown diagnostic occurred. `make build` succeeds and `bin/dockair --version` reports **0.6.0**.

- A default-network Compose project creates its DNS helper and reaches the HTTP service by `web` and `api.internal`. Repeated `up` keeps workload IDs; health-gated startup, stop/start and `down` work.
- Two networks use the same `web` alias for different servers. An alias present only on the other network returns NXDOMAIN. Shared aliases return both live IPv4 addresses. Stops, removals and restarts update the table.
- UDP and TCP lookups pass. Local AAAA queries return NOERROR with zero answers; external `example.com` lookup forwards successfully.
- The helper restarts with a different IPv4 address while workloads remain running. Their read-only resolver files update in place and queries recover. Gateway restart preserves the existing helper run. Network removal cleans up its helper.
- A separate native check verifies resolver-file updates for a non-root workload with a read-only root filesystem. Unit checks verify stable file identity, symlink/hard-link rejection, names, membership, ownership and helper replacement protection.
- Resolver protection covers tmpfs, bind and volume mounts, including paths containing `.` or `..`. A failing regression exposed macOS host symlink resolution in guest mount destinations; guest paths now normalize lexically, and explicit mounts still override matching image volumes.

The implementation uses one **256 MiB, one-vCPU CoreDNS 1.14.7 VM per used managed network**. Record updates take a few seconds; offline helpers retain their last published records. See the [DNS contract](SERVICE_DNS.md) and [Compose matrix](COMPOSE.md).

The final run logged a transient helper-readiness timeout; retry recovered service and the DNS suite completed successfully.

The first expanded concurrent run also hit a sandbox startup assertion (the two-second deadline expired before its output marker) and an EOF while waiting for a short-lived built container. Both tests then passed together, and the complete concurrent rerun passed all 69 tests. Their causes remain unconfirmed; no lifecycle fix is claimed. Native failure diagnostics were retained for follow-up investigation under concurrent load.

Those two follow-ups are investigated and corrected in **0.6.1** above.

## 0.5.1: HTTP shutdown drainage

Verified on **2026-09-10** with Apple Container **1.3.1**, Docker CLI **29.8.0**, Compose **5.5.1**, macOS **26.6.2** and Xcode Swift **6.3.3**. `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` passes strict formatting and **60 Swift tests**, including **five native suites** and both Dockerfile builds. Tests completed in **24.9 seconds**, excluding compilation. No SwiftNIO late-shutdown diagnostic occurred; strict mode makes that condition fatal. `make build` succeeds and `bin/dockair --version` reports **0.5.1**.

- A held image pull reproduced premature shutdown with both a connected client and a client that had already disconnected. Both cases failed before the fix, and a repeat emitted the same two SwiftNIO diagnostics recorded in 0.5.0. A completed-pull control passed, isolating the failure to response work that outlives socket closure.
- The regression now covers four cases: streaming pulls and ordinary image-list responses waiting before headers, each with and without prior client disconnect. Shutdown stays pending until the fixture runtime returns, then completes and removes the socket.
- A real Unix-socket test closes idle connections, partial request bodies, events, following logs, a half-closed terminal attachment, a pre-start attachment and a container wait. It also races new ping connections against shutdown, verifies the stop API response and four concurrent stop callers, and confirms the running container survives.
- The native recovery suite checks clean SIGTERM exit and explicitly rejects the original diagnostic in the gateway log. SIGKILL recovery, persistent TTY input, resize, exit observation, Compose supervision, volumes, networking and sandbox cancellation all pass.

The defect was a lifetime mismatch: closing a socket cancels its Swift task, but does not wait for a suspended native call to return. `GatewayServer.stop()` previously shut down the event loops while that task could still write or close its channel. The server now tracks sockets and request tasks independently, closes admission on shutdown, and drains both before stopping SwiftNIO. This also covers server-start failure cleanup. A native call that ignores cancellation can delay graceful shutdown until it returns; running containers remain alive.

Service DNS and network aliases were the next compatibility milestone and are implemented in 0.6.0 above.

## 0.5.0: restart supervision, health checks and a Compose subset

Verified on **2026-09-10** with Apple Container **1.3.1**, Docker CLI **29.8.0**, Docker Compose **5.5.1**, macOS **26.6.2** and Xcode Swift **6.3.3**. `make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` passes strict formatting and **58 Swift tests**, including **five opt-in native suites** (53 default tests). The complete native-enabled run took approximately **24.0 seconds** with cached images, excluding compilation. `make build` succeeds; `bin/dockair --version` reports **0.5.0**.

- The real Compose plugin starts the two-service [example](../examples/compose-dockair/README.md), waits for a `service_healthy` dependency, reads a shared file through a read-only volume, reports health, and preserves container IDs on repeated `up`. Stop/start and `down -v` pass; the latter leaves no test containers or volumes in its metadata.
- A native `on-failure:2` container executes three runs. `docker wait` returns its final exit **7** and immediate inspection reports **`2 exited 7`**.
- Explicit native health checks transition from unhealthy to healthy after creating a readiness file. Health filtering finds the container. A separate native probe with a **100ms** timeout cancels its long-running exec while the container remains running.
- A real Dockerfile with `HEALTHCHECK` is built through the classic build API. Image inspection preserves its test command, the inherited check runs and recovers, and `--no-healthcheck` removes health state. The original native Dockerfile/entrypoint build test also passes.
- New contract coverage validates restart and health options before resource creation, retry limits including failed native starts, backoff, manual stop/start, startup policy differences, ownership checks, pending retries during native teardown, inherited overrides and disabling checks, startup grace, bounded history/output, cancellation, health filtering/recovery and stale result rejection.
- All previous native lifecycle, sandbox, terminal and SIGKILL/SIGTERM recovery checks pass alongside the new suite.

Three integration details were corrected during verification. An isolated Docker config initially hid the installed Compose plugin; the harness now copies only plugin search directories, preserving credential isolation. The first health formatter emitted a time without its date, which Compose correctly rejected; a focused parsing regression now verifies full RFC 3339 timestamps. Under concurrent native testing, `docker rm` immediately after `docker wait` exposed Apple's delay between process exit and VM teardown. A deterministic fixture reproduces that ordering; unforced removal now waits up to five seconds for the same owned native run to stop and retains the runtime's unforced deletion check.

A fixture with a future native start timestamp also exposed incorrect grace scheduling when `StartPeriod` is zero. Zero now explicitly disables grace, independent of clock skew; the original fixture case passes. Probe output remains within 4096 UTF-8 bytes even for binary input.

The passing concurrent run emitted **two SwiftNIO shutdown diagnostics** about scheduling work after an event loop had shut down during the gateway recovery suite. They did not fail the tests. This transport follow-up is resolved in **0.5.1**, as recorded above.

Test containers, networks, Compose volume data and test image tags were cleaned up. Pulled base images and Apple's native builder cache remain. The Compose matrix is limited to `network_mode: none`; service DNS and aliases remain the next compatibility milestone. See [COMPOSE.md](COMPOSE.md) and [COMPATIBILITY.md](COMPATIBILITY.md).

## 0.4.0: gateway restart recovery

Verified on **2026-09-09** with Apple Container **1.3.1**, Docker CLI **29.8.0**, macOS **26.6.2** and Xcode Swift **6.3.3**. `make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` passes strict formatting and **45 Swift tests**, including **four opt-in native suites** (41 default tests). The combined run completed in approximately **15.0 seconds** with cached images. `make build` succeeds and `bin/dockair --version` reports **0.4.0**. Dockerfile builds were not re-run for this update.

- A separate gateway process starts a real interactive shell, is killed with **SIGKILL**, and restarts against its persisted data. The same native start survives; reattached stdin works and the guest terminal resizes to **43×113**.
- A second, graceful **SIGTERM** shutdown preserves that shell again. After reattachment, `exit 29` is returned by `docker wait` and inspection; the terminal FIFO is removed.
- A managed container started through Apple's CLI is discovered by periodic reconciliation. A native stop completes its Docker wait, and the Docker events subscriber receives both `start` and `die`.
- A container that exits **31** while the gateway is absent remains explicitly unknown after startup (`ExitCode: -1`, wait `501`). Recovery does not fabricate a missed exit code.
- Contract tests cover restored waits/resizing, one observer per run, stale completion rejection, native ownership mismatch, interrupted wait recovery, persistent FIFO descriptors, and rejection of missing/replaced/symlink input paths.
- Existing native foreground, binary stdin/EOF, interactive run/exec, detach/reattach, lifecycle, networking, volume and sandbox cancellation tests pass alongside recovery.

The native recovery test exposed a state transition mismatch: Apple's wait returned **29** while its snapshot still reported the VM as running during teardown. The saved result was correct, but Docker inspection temporarily showed `ExitCode: 0`. A confirmed exit now takes precedence for the matching start in Docker inspection, listing, info counts and wait conditions. The contract test deliberately holds the native snapshot in `running` after delivering an exit, and the native test verifies immediate inspection after `docker wait`.

The first baseline run also exposed intermittent metadata-lock retention during concurrent process launches. A deterministic descriptor-duplication regression reproduced the same shared open-file-description lifetime as fork. `O_CLOEXEC` does not cover the interval before exec; Store now explicitly unlocks before closing. Both the new regression and the existing locking tests pass.

Native suites removed their test containers and networks. Pulled images remain cached. Terminal recovery applies to TTY input created by 0.4.0 after a successfully saved start; ordinary stdin, older stdin pipes, exec recovery, native VM loss and historical event replay remain outside this contract. See [COMPATIBILITY.md](COMPATIBILITY.md).

## 0.3.0: foreground runs and interactive terminals

Verified on **2026-09-09** using macOS **26.6.2**, Xcode Swift **6.3.3**, Docker CLI **29.8.0**, and Apple Container **1.3.1**. `make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` passes strict formatting and **all 39 Swift tests**, including the three opt-in native suites. The default suite contains 36 tests. The combined native-enabled run completed in approximately **13.0 seconds** with cached images. `make build` produces the optimized release binary, which reports **0.3.0**.

- Foreground `docker run` drains output from short-lived containers and preserves exit code **23**. `docker logs` remains available after exit.
- Piped `docker run -i` and `docker exec -i` transfer **128 KiB** of binary stdin through the native runtime, honor EOF, and drain output. Exec preserves exit code **7**.
- Real controlling pseudo-terminals exercise `run -it`, shell input, initial sizing, resize to **37×111**, Ctrl-C, split Ctrl-P/Ctrl-Q detach, custom Ctrl-X/Ctrl-Y detach, reattach, and exit code **19**. `run -t` without stdin produces raw terminal output.
- Interactive exec exercises shell input, resize to **41×109**, output, and exit code **17**, while the parent container remains running.
- A socket-level test sends **1 MiB** of binary input, including bytes coalesced with the HTTP upgrade request, and verifies half-close handling and raw TTY versus Docker-framed ordinary output.
- Default regressions cover split detach sequences, invalid dimensions, dimensions supplied during exec creation, closed stdin without SIGPIPE, and large short-lived foreground output.
- Existing native Docker lifecycle, networking, volume, exec, sandbox deadline, and cancellation checks pass alongside terminal tests. Dockerfile builds were not re-run for this update; their earlier validation is recorded below.

The first concurrent native run exposed a descriptor-ownership error: Apple's XPC file-handle serializer closes the supplied descriptor without invalidating the caller's `FileHandle`. Later cleanup could close a reused socket, causing an NIO `EBADF` crash. Native stdio now transfers duplicate descriptors with non-owning wrappers; a focused regression proves that the original descriptor remains valid. The native log descriptor receives an owning wrapper. A separate child-process regression reproduced a retained metadata lock; `daemon.lock` now uses `O_CLOEXEC`.

The Ctrl-C harness waits for the guest child to signal readiness before interrupting it, avoiding a race with shell process startup. Docker 29.8.0 may return **1** when `docker attach` recognizes its detach keys locally; the test accepts that client behavior and verifies that the container stays running and accepts another attachment.

The successful native suites removed their temporary containers and networks. The three stopped containers left by the initial crashed run were also removed. Pulled images remain cached.

In 0.3.0, container output used Apple's persistent combined stdout/stderr log. Non-TTY exec preserved separate streams. Stdin attachment depended on the gateway that started the container. See [current behavior](COMPATIBILITY.md).

## 0.2.2: lifecycle honesty and contract mismatches

Verified on 2026-09-09. Strict formatting and **31 default Swift tests** pass (native suites remain opt-in and were not re-run).

Start registers an exit monitor even if `state.json` cannot be written. `/wait` reads an in-memory completion table so a persist failure cannot hang. Store records whose native VM is gone list and inspect as `dead`. `GET /info` reports a real image count. Image `dangling` filters untagged digest names. Push `?tag=` replaces the tag instead of appending it. Kill of a stopped container is `409`. Network delete refuses in-use networks. Invalid container name-filter regex is `400`. `linux/amd64` enables Rosetta. Mutation-gate release is deferred; build extraction and log tailing no longer pin the Gateway actor.

## 0.2.1: terminal-originated runs and pull progress

Verified on 2026-09-08 with Docker 29.8.0 and Apple Container 1.3.1. Strict formatting and **22 default Swift tests** pass; this update adds three regression tests.

Docker includes nonzero `HostConfig.ConsoleSize` metadata when invoked from a terminal, even with `run -d` and `Tty: false`. The old validator rejected those dimensions with `501 terminal sizing`. Earlier Docker integration tests used pipes, which sent zero dimensions and missed this case. The corrected validator accepts well-formed dimensions while still rejecting TTY requests and malformed sizes. A real 32×120 pseudo-terminal run succeeded, native inspection confirmed the container was running, and logs contained `DockAir works`.

Pull progress now forwards aggregate byte and completed-blob counts from Apple's XPC callbacks as Docker `progressDetail` messages. A bounded latest-update buffer and one publisher coalesce frequent callbacks. A regression test holds image pulling open until the HTTP client sees progress, proving that updates reach the client before completion. A fresh `busybox:1.37.0` pull displayed its first progress bar at about 1.8 seconds and continued through 17.33 MB / 52 blobs before completing at about 29.5 seconds. Upstream totals can grow as manifests reveal more content.

The 0.2.1 release was built and the user's gateway restarted on its existing socket. Test containers and the temporary test gateway were removed; the user's Apple Container service remains running.

## 0.2.0 foundation validation

Verified on **2026-09-08** using macOS **26.6.2**, Apple Silicon, Xcode Swift **6.3.3**, Docker CLI **29.8.0**, and Apple Container **1.3.1** (commit `a9a62e2`).

DockAir's CLI, gateway, runtime adapter and tests are Swift. Native lifecycle, image, networking, exec and sandbox operations use XPC. Builds invoke Apple's Swift CLI.

Apple's signed, notarized release package was unpacked into a temporary directory and run with a separate temporary data directory. No global Docker socket or Docker context was replaced.

## Passed

- `make check`: strict Swift formatting plus **19 default tests**. Two additional native suites are opt-in.
- `make build`: optimized arm64 Swift release in `bin/dockair`. The release binary passes background start, status, doctor, environment, stop, Docker exec, native `--init` configuration and the sandbox profile checks.
- Default coverage includes real Docker API negotiation over a private Unix socket, request validation, large integer preservation, concurrent create serialization, metadata persistence/rollback/locking, prototype-state migration, volume ownership, socket file/symlink protection, tar validation and log tailing.
- A missing daemon socket returns an error without an NIO promise leak or crash.
- One hundred short subprocesses finish without losing their termination notification. A separate test verifies live output arrives before process exit and another verifies the subprocess deadline.
- Both native suites pass with `DOCKAIR_TEST_BUILD=1`: real Docker workflows and sandbox cancellation.
- Native Docker checks cover API negotiation, info, image pull/list/inspect, labeled volumes, detached run, CPU/memory settings, inspect, list, logs, stop/start and removal.
- Real exec preserves separate stdout/stderr and exit code **7**.
- Two simultaneous microVMs share one volume. The reader's mount rejects writes; in-use volume deletion is refused.
- Network create/inspect/remove and a published loopback HTTP port returning the expected response body.
- A process exiting **23** is reported correctly by both `docker wait` and container inspection. Docker's pre-start `next-exit` registration succeeds.
- A Dockerfile build, image inspection, default entrypoint/command execution, explicit entrypoint reset, tagging and image removal.
- The sandbox profile verifies a read-only script mount and blocked outbound networking.
- Native sandbox deadline and task cancellation checks complete and remove their VMs. CLI checks return **124** for a two-second execution budget and **130** for SIGINT, followed by an empty sandbox-container listing. The warmed deadline check took about **2.26 seconds**, including cleanup.

The native suites completed in approximately **15.9 seconds** with cached images. These timings describe a particular warmed run, not latency guarantees.

## Runtime compatibility corrections

Apple Container 1.3.1's Swift package needs three adapter-level corrections:

- Supply the matching vminit **0.42.0** default when upstream package consumption produces `vminit:latest`.
- Assign `Flags.Management.useInit` explicitly because its full initializer omits the assignment.
- Encode process-kill signals as strings over XPC. Upstream `ClientProcess.kill` sends an integer, while its server requires a string; without this correction, sandbox cancellation cannot kill the guest.

The latter mismatch was reproduced by a failing deadline check and verified after the correction with real cancellation tests. Sources: [client process implementation](https://github.com/apple/container/blob/1.3.1/Sources/Services/ContainerAPIService/Client/ClientProcess.swift), [server signal decoding](https://github.com/apple/container/blob/1.3.1/Sources/Services/ContainerAPIService/Server/Containers/ContainersService.swift).

## Host networking observation

Earlier runs encountered `No route to host (errno: 65)` in Apple's port-forwarding helper. The same workload failed through Apple's own CLI while direct guest-IP HTTP worked. Later checks succeeded through both the native control and DockAir; System Settings showed Local Network access enabled for `container-runtime-linux`. No DockAir port-mapping change was needed. The precise cause of that transient host/runtime failure was not established.

Published ports rely on Apple's runtime helper and macOS local-network access. See [Apple's local-network privacy implementation](https://github.com/apple/container/blob/1.3.1/Sources/ContainerOS/LocalNetworkPrivacy.swift).

## Verification boundaries

Private-registry credential forwarding, remote pushes, general Compose, Buildx, Testcontainers, Dev Containers, memory ballooning, filesystem notification forwarding and GPU access were not certified. See [COMPATIBILITY.md](COMPATIBILITY.md) for the implemented contract and [IMPLEMENTATION.md](IMPLEMENTATION.md) for architecture.

## Repeat

```sh
make check
make build
container system start
container image pull python:3.12-alpine
DOCKAIR_TEST_BUILD=1 make test-native
bin/dockair sandbox examples/ai-sandbox/verify_profile.py
```

Native tests remove their own containers and networks. Pulled images and Apple's builder cache remain in the selected runtime. Stop the builder with `container builder stop` when it is no longer needed.
