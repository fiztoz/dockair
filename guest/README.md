# Optional guest sync image

> This image is built on the stock **0.54.0** init and was verified on Apple Container **1.7.1**. It has not been rebuilt on 0.60.1 or verified on 1.8.0, which this checkout requires.

The Apple Container 1.7.1 guest kernel boots `/sbin/vminitd`. This image adds a small PID 1 launcher at that path. The launcher starts the receiver, bind-mounts Apple's original binary back onto `/sbin/vminitd`, then execs it with its original arguments. Apple's agent still runs as PID 1, including its usual port 1024 service and its `/.cz-init` mounts. The receiver also exposes a read-only, host-CID memory sampler on port 4041 for the optional runtime's balloon controller.

Build the linux/arm64 OCI archive from the cached stock vminit 0.54.0. The build checks every input blob against the pinned stock OCI index, cross-compiles the receiver with Go 1.27.4 and writes a content-tagged custom image. It requires Python 3.9+, the Go toolchain and the dependency in `go.sum`. No VM is required to build it.

```sh
python3 guest/build-image.py
container image load --input .build/guest/vminit-sync.tar
```

Use the exact `localhost/dockair/vminit:...` tag printed by the script as `DOCKAIR_INIT_IMAGE` for the gateway that creates the workload. The stock and custom images have separate references. The guest must have a writable ext4 root filesystem. The receiver reserves `/.dockair-sync` for the one-way host mirror. Source mounts remain independent.

For a local run from the repository root, start Apple Container and cache `alpine:3.22`, then build the DockAir executable with `make build`. The following example builds and selects the optional guest in a separate gateway. Press Ctrl-C to end the foreground watch before the cleanup commands.

```sh
image=$(python3 guest/build-image.py)
init_ref=$(printf '%s\n' "$image" | head -n 1)
container image load --input .build/guest/vminit-sync.tar
state=$(mktemp -d /private/tmp/dockair-sync.XXXXXX)
DOCKAIR_INIT_IMAGE="$init_ref" DOCKAIR_DEFAULT_NETWORK_ANCHOR=0 bin/dockair start --data-dir "$state"
socket="unix://$state/docker.sock"
workload=$(docker --host "$socket" run -d --pull=never --network none --memory 256m alpine:3.22 sleep 600)
bin/dockair watch --data-dir "$state" --source examples/compose-stack/src "$workload"
docker --host "$socket" exec "$workload" ls -la /.dockair-sync
docker --host "$socket" rm -f "$workload"
bin/dockair stop --data-dir "$state"
```

## Linux ownership on shared Mac directories

Build the ownership-aware variant for a Compose project whose services run
in separate Apple Container VMs and call `chown` on a shared directory. It
uses the stock container runtime and kernel. The optional guest serves each
eligible directory bind through FUSE backed by the original VirtioFS share.
Linux ownership and mode live in extended attributes on the original Mac
files. The file contents remain directly accessible in the host directory.

```sh
python3 guest/build-image.py --bind-ownership --output .build/guest/bind-ownership.tar
container image load --input .build/guest/bind-ownership.tar
```

Set `DOCKAIR_INIT_IMAGE` to the exact tag printed by the builder before
starting the project's gateway. Create fresh containers there. Existing
containers retain the init image selected when they were created. To run
the two-VM acceptance check, cache the ARM64 `python:3.12-alpine` image
and pass the same init tag.

```sh
python3 guest/verify-bind-ownership.py --dockair bin/dockair --init-image "$DOCKAIR_INIT_IMAGE"
```

The check changes the Linux owner and mode of a share root and an existing
file, writes as a non-root user, and verifies the result from the Mac and
the second VM. It also exercises read-only mounts, permission denial,
rename and hard links. The original Mac owner and mode of the pre-existing
paths are checked after the guest changes.

This applies to Docker directory bind mounts. File binds, socket forwarding
and named volumes use their existing mechanisms. Linux processes see
private ownership metadata through ordinary `stat`. A host copy that
discards extended attributes discards that metadata. Read-only consumers
can see metadata written by other VMs. Advisory locks remain local to each
VM. The mount uses `nosuid` and `nodev`, excludes file capabilities and
provides regular-file and directory creation. Set-ID executables, device
creation and unnamed temporary files are outside its supported scope.
Creating a symlink as another UID depends on the backing filesystem's
support for extended attributes on symlinks.
[Go-FUSE](https://github.com/hanwen/go-fuse) · [Native qualification](../docs/VERIFICATION.md#authentik-and-linux-ownership-across-two-vms)

## Wire protocol

Port 4040 accepts one host-CID connection at a time. Requests and acknowledgments consist of a four-byte, big-endian length followed by UTF-8 JSON. Send one request, then read its acknowledgment. Success returns `{"ok":true}`. An error returns `{"ok":false,"error":"…"}` and closes the session.

| Request | Effect |
| --- | --- |
| `{"op":"begin","container":"native-id"}` | Selects the workload's reserved mirror. Creates a new directory on first use and empties the previously owned directory when reconnecting. |
| `{"op":"mkdir","path":"src"}` | Creates a directory inside an existing parent. |
| `{"op":"put","path":"src/app","data":"aGk="}` | Atomically replaces a regular file with its base64-decoded contents. |
| `{"op":"rename","path":"src/app","to":"src/main"}` | Moves a tracked entry within the mirror. |
| `{"op":"remove","path":"src"}` | Removes the entry and its descendants. |

The initial snapshot sends directories before children. Incremental operations use the same connection. Writes are file-atomic. A reconnect begins a fresh snapshot, so it can expose a partially populated mirror during the transfer. The initial request and an incomplete frame have a 30-second deadline. A complete initialized session can remain idle between edits.

The mirror supports regular files and directories, with directories created at 0755 and regular files at 0644 subject to the guest umask. It supports up to 16,384 tracked entries, 256 MiB of tracked content, 4 MiB per file, and 8 MiB per frame. Paths are relative, at most 4096 bytes and 64 components. The receiver refuses symlink traversal and nested mounts. It writes files by creating and renaming new inodes, so an existing hard link cannot direct writes elsewhere.

The receiver holds its initial directory descriptor across reconnects. An existing directory from an unknown owner, a replacement inode, a read-only root filesystem or a workload mount overlapping the mirror makes initialization fail. A VM reboot drops that ownership record. Recreate the disposable workload or move its old mirror aside before starting a new sync.

Run the portable regression suite from `guest/` with `go test -race ./...`. macOS tests use ordinary directory descriptors. The linux/arm64 production build uses `openat2` with `RESOLVE_NO_XDEV`, `RESOLVE_BENEATH`, and `RESOLVE_NO_SYMLINKS`.

## Host-side limits

The watch command reads regular files below the selected source directory. It
skips symlinks, copies file contents, and creates directories. Each FSEvents
notification triggers a rescan, so a coalesced or dropped notification batch
still converges to the current source tree. The host currently accepts up to
10,000 entries, 64 directory levels, 4 MiB per file, and 64 MiB total file
content. Choose the source subtree the workload actually watches. Executable
modes, ownership, extended attributes, and transient host operations that
leave the same final tree are outside this mirror's contract. Startup performs
a full transfer to the dedicated guest mirror.

## Init-disk read-ahead

The regular opt-in guest uses 16 KiB of read-ahead on the disk backing
the guest's own ext4 `/`. PID 1 verifies the whole block
device and reads the kernel queue setting back before starting Apple's
agent. A successful boot logs `dockair init-disk MAJOR:MINOR read-ahead
OLD -> 16 KiB verified`. An unsupported disk layout or queue error is
logged and the launcher continues booting. The receiver, Apple's agent,
workload disk settings and the stock Apple runtime use their usual paths.

On the shipped Apple runtime, the opt-in guest saved a paired median
83.29 MiB of cold worker footprint and added 53.59 ms from container
creation to workload readiness compared with the previous regular guest.
DockAir still selects Apple's stock init image unless a caller supplies
`DOCKAIR_INIT_IMAGE`. [Native benchmark and parity results](../docs/IDLE_MEMORY_FEASIBILITY.md#init-disk-read-ahead-on-the-shipped-apple-runtime)

```sh
python3 guest/build-image.py --init-readahead-kib kernel --output .build/guest/kernel-read-ahead.tar
python3 guest/build-image.py --init-readahead-kib 16 --output .build/guest/16k-read-ahead.tar
```

The two regular images can be selected by their content-derived tags.
`--init-readahead-kib kernel` leaves the guest kernel's queue setting
untouched. This option also reproduces the original regular guest.

### Diagnostic init-disk read-ahead

For the [idle memory experiment](../docs/IDLE_MEMORY.md), `guest/build-image.py --startup-detail --output .build/guest/startup-detail-vminit.tar` builds a separate diagnostic shim. The startup benchmark can pass `DOCKAIR_DIAGNOSTIC_INIT_READAHEAD_KIB=16` on the guest kernel command line. Before starting Apple's guest agent, diagnostic PID 1 identifies the whole ext4 disk backing its own root, sets that disk queue's `read_ahead_kb` to 16, reads it back and logs the verified change. Omitting the argument gives the control measurement using the same diagnostic image.

## Building with a custom process helper

Pass `--vmexec` and an explicit `--output` to select a helper for the
opt-in guest. The builder checks the replacement is a static Linux arm64
executable, writes it at the existing root-owned `/sbin/vmexec` path with
mode 0755, and includes its digest in the OCI tag.

```sh
python3 guest/build-image.py --vmexec /path/to/vmexec --output .build/guest/slim.tar
```

For a startup or read-ahead comparison, add `--startup-detail`, choose a
separate output archive and pass that archive directly to the private memory probe.
