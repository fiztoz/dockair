# Linux Cloud Hypervisor client

The experimental `dockair-cloud` executable uses the CloudHypervisor client from [apple/containerization 0.60.1](https://github.com/apple/containerization/tree/0.60.1/Sources/CloudHypervisor). It sends one request to a local VMM on Linux. It does not install or supervise a hypervisor, allocate cloud servers, run the Docker gateway on Linux, or expose a remote management API.

## Build and run

Use Swift 6.2 or later. The Linux target does not build Apple's macOS XPC services. Run the CLI on the same trusted Linux host as Cloud Hypervisor. For a real VM you need a compatible host architecture, a working KVM device accessible to your account and compatible guest boot files. A server being ARM64 is not sufficient.

```sh
swift test --disable-automatic-resolution -j 4 --filter DockAirCloudTests
swift build -c release --product dockair-cloud
.build/release/dockair-cloud --help
```

Start a fresh Cloud Hypervisor process yourself in a private directory with a restrictive umask. For example, in one terminal:

```sh
(umask 077; dir=$(mktemp -d /tmp/da-ch.XXXXXXXX) || exit 1
 printf 'Socket: %s/api.sock\n' "$dir"
 exec cloud-hypervisor --api-socket "$dir/api.sock")
```

Use only a socket you control. The client checks the absolute path (103 bytes maximum), ownership and mode (0600 or 0700), rejects a symlink at the socket and checks its parent. These checks do not authenticate the process behind a socket or prevent a concurrent path swap. Treat anyone who can replace the socket, VMM or config as trusted.

Example `vm.json` for an x86-64 guest with a self-contained initramfs; change the paths, kernel and console for your guest. No network or disk is requested.

```json
{
  "cpus": {"boot_vcpus": 1, "max_vcpus": 1},
  "memory": {"size": 536870912},
  "payload": {"kernel": "/srv/guest/vmlinux", "initramfs": "/srv/guest/initramfs.cpio.gz", "cmdline": "console=ttyS0"},
  "console": {"mode": "Off"},
  "serial": {"mode": "Tty"}
}
```

Use a trusted regular JSON file up to 1 MiB. The pinned client models cpus, memory, payload, disks, net, fs, vsock, console and serial. Unsupported fields that would be lost on encoding cause a local error, except null object entries. Host paths in a VM configuration are interpreted by the VMM. Do not accept untrusted configs or put secrets in the command line or status output.

```sh
# In another terminal, set SOCK to the exact socket printed above.
set -e
cli=.build/release/dockair-cloud
"$cli" create --socket "${SOCK:?set SOCK}" --config vm.json
"$cli" boot --socket "$SOCK"
"$cli" status --socket "$SOCK"
"$cli" pause --socket "$SOCK"
"$cli" resume --socket "$SOCK"
"$cli" shutdown --socket "$SOCK"
```

Shutdown targets the VM, not the VMM process. Stop the operator-managed VMM separately before removing its private directory. Status returns the modeled VM info as JSON. Exit 0 means acknowledgment, 1 a rejected operation or response/read failure, 2 a local argument/validation error, and 3 an **unknown mutation outcome**. Do not replay a mutation after a lost response. Check status and the VMM logs first.

## Opt-in KVM verification

Only the socket tests were run on ARM64 Linux here. The following Linux-only test starts a fresh VMM with a temporary socket, no disks or network, 1 CPU and 512 MiB. Use trusted, absolute paths. The supplied initramfs must mount procfs, read the value of `dockair.probe=` from /proc/cmdline, print exactly `DOCKAIR-READY <value>` on a line by itself on the serial console and stay running. A kernel echo of the command line is not enough. Use ttyAMA0 on ARM64 or ttyS0 on x86-64.

```sh
DOCKAIR_TEST_CLOUD=1 DOCKAIR_TEST_VMM=/usr/local/bin/cloud-hypervisor \
  DOCKAIR_TEST_KERNEL=/srv/guest/vmlinux DOCKAIR_TEST_INITRAMFS=/srv/guest/probe.cpio.gz \
  swift test --filter nativeCloudHypervisor
```

The test checks Created, Running, Paused, Running and Shutdown and requests VMM shutdown via the private API. If it reports a surviving VMM, inspect the printed private directory before cleaning it up. It never sends a signal by PID.
