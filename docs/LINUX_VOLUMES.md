# Linux volume ownership

DockAir 0.17 creates new anonymous volumes as sparse journaled ext4 disks. This includes image-declared `VOLUME` paths and anonymous structured mounts. Guest root can change numeric owners and permission bits; PostgreSQL and Redis can initialize their default data directories. Existing anonymous volumes keep their host-directory backing.

## Automatic backing for named volumes

For an application that calls `chown` on a shared **bind directory**,
the optional ownership-aware guest provides Linux owner, group and mode
while the Mac and other VMs continue to share the underlying files.
[Guest setup and limitations](../guest/README.md#linux-ownership-on-shared-mac-directories)

DockAir Compose decides at creation when a new project-owned volume needs to be
mounted by two services at the same time. It creates a shared host directory for
those services, including a read-only sidecar. It counts each service once and
keeps the automatic first-mount choice for jobs that must finish before their
successor starts. Explicit driver options take precedence. Existing volumes
keep their backing and contents.

For a sidecar in an optional profile, enable that profile on the first `up` or
declare `driver_opts: {type: directory}` when simultaneous access is required.
A directory share has the guest ownership limits described below.
[Compose usage and verification](COMPOSE.md#share-a-named-volume-between-running-services)

A named volume created without a backing choice (`docker volume create NAME`, a
single-consumer Compose volume, or `-v NAME:/path` creating it) starts undecided. Its first mount chooses the backing:

- **ext4**, when the mount target is at or under a path the image declares as `VOLUME` (for example `postgres` at `/var/lib/postgresql/data`, `mariadb`/`mysql` at `/var/lib/mysql`, `mongo` at `/data/db`, `redis` at `/data`), or exactly at the image's `WORKDIR` (Valkey 9 declares no `VOLUME` but `chown`s its working directory `/data`), or exactly at `/var/lib/docker`, and the volume is still empty and unreferenced. An inner Docker engine keeps owned files and overlay layers there, which a shared directory cannot hold: Docker in Docker stops at `chmod /var/lib/docker: operation not permitted`. `docker:dind` declares that path as a `VOLUME`; the Dev Containers docker-in-docker Feature mounts a named volume there without one. The disk is sparse with a 64 GiB capacity, and `docker volume inspect` then reports `Options` `{"type":"ext4","size":"64G"}`.
- **A shared host directory** otherwise, for good.

Why: Apple's shared directories (VirtioFS) cannot keep Linux owners. Inside a share, `chown` silently does nothing and every file shows as owned by root; on the share's root directory, `chown` and `chmod` fail with `Operation not permitted`. Database initializers `chown` their data directory and refuse one they do not own, so they fail on shared directories.

`--opt type=directory` keeps a shared host directory and opts out; `--opt type=ext4` chooses ext4 up front. Volumes created by earlier DockAir versions keep their backing.

To give a host directory a stable volume name, specify its absolute path as
the local driver's device. Create the directory before the first workload
mounts the volume. For example, to share files from the current checkout:

```sh
mkdir -p "$PWD/shared-data"
docker volume create --driver local --opt type=none --opt o=bind \
  --opt "device=$PWD/shared-data" project-data
```

In Compose, use the same three values under the volume's `driver_opts`.
Set a service's mount to `project-data:/data:ro` for read-only access.
`docker volume rm` and `dockair compose down --volumes` remove the volume
registration. Files under `device` remain in the host directory.

Docker Desktop, OrbStack, Colima and similar engines run every container in one Linux VM, where a volume is a directory on that VM's disk: many containers can share it and keep owners. Apple Container gives each container its own VM. Its kernel has no NFS client and no 9p transport other than virtio, and its container API mounts only block devices, VirtioFS and tmpfs, so DockAir cannot serve one Linux filesystem to several VMs at once (see apple/container #1413 and #1911). Shared host directories remain the way to share live data between running containers.

## Database data on bind mounts

Many official compose files keep database data in a project folder, for example Immich's `./postgres:/var/lib/postgresql/data`, Supabase's `./volumes/db/data` and Mattermost's `./volumes/db/var/lib/postgresql/data`. A bind mount is a VirtioFS share of that folder, which cannot keep Linux owners, so PostgreSQL refuses to start in it.

When a bind mount's target is at, under or above a path the image declares as `VOLUME`, or its `PGDATA` (Supabase's `supabase/postgres` declares no `VOLUME` but sets `PGDATA=/var/lib/postgresql/data`), and its source folder is new (created by DockAir), empty (apart from Finder's `.DS_Store`) or holds only DockAir's disk, DockAir stores a sparse 64 GiB ext4 disk at `<folder>/.dockair-volume.ext4` and mounts that instead:
- The database works and its data stays in the folder you chose, but as one disk file rather than loose files.
- A new disk's top directory takes the owner and mode of the image's directory at that path, as copy-up gives a named volume, but no image content, because Docker never copies content into a bind mount. A non-root process can then write where it could on a plain share; Mattermost writes its config into such a folder.
- The disk is reused on later runs and survives `docker compose down -v`, as a bind mount's files would.
- `docker inspect` still reports the folder as the bind's `Source`.
- Like other ext4 volumes, the disk can be used by one running container at a time.
- A folder that already holds other files is never hidden: it stays a plain bind mount.

To keep the files loose instead, put anything else in the folder before the first start.

## Persistent named storage

```sh
docker volume create --opt type=ext4 --opt size=4G postgres-data
docker run -d --name postgres --memory 512m --cpus 1 \
  -e POSTGRES_PASSWORD=local-dev -v postgres-data:/var/lib/postgresql/data \
  postgres:17.6-alpine
docker stop postgres
docker rm postgres
# Reuse postgres-data in a new PostgreSQL container to retain the database.
```

For `type=ext4`, the local driver accepts an optional `size`. Sizes are integer bytes or integers with K, M or G suffixes, interpreted in binary units, with either letter case. The request must be 64 MiB–64 GiB and aligned to 4096 bytes. The default is 1 GiB for `--opt type=ext4`; anonymous and automatically chosen ext4 volumes get 64 GiB, used only as data is written. This is the formatter's minimum content-capacity request: the 4 MiB ordered journal and 128 MiB block-group rounding can increase the logical disk size. Sparse disks consume host space as data is written; capacity does not reserve physical storage. Resizing existing volumes is unsupported.

`docker volume inspect` reports the requested options and the backing image at `~/.dockair/volumes/NAME/data.ext4` as `Mountpoint`. macOS cannot browse that path as a directory. Access files through the owning container. Native filesystem settings use cached block I/O and fsync synchronization. Backing files are private mode 0600 and are synced before volume metadata is published.

## Image content in new volumes

Like Moby (`populateVolumes`, then `copyExistingContents` with continuity's `fs.CopyDir`), the first container created with a volume copies the image's content at the mount destination into it, including the destination directory's own owner and mode. That gives Compose's `./app:/app` plus `/app/node_modules` its image-built modules, and a non-root database (`user: postgres`) a data directory it owns.

DockAir reads the content on the host from the created container's root filesystem image (the image snapshot, before the first start) through Apple's ext4 reader, so no helper VM runs. An ext4 volume's disk is rebuilt with the content and owners and atomically replaces the empty one; a host-directory volume receives files, directories, symlinks, hardlinks, modes and modification times, but no owners (VirtioFS cannot keep them) and no setuid, setgid or sticky bits.

Copy-up applies to volumes no container has mounted yet (tracked from DockAir 0.21 on, so earlier volumes are left alone) and to destinations the image has as a directory. Unlike Moby, a volume that stays empty after its first mount is not filled by a later container. On ext4 volumes, extended attributes are copied, file capabilities (`security.capability`) and ACLs included; DockAir reads them from the image's ext4 inodes itself, because Apple's reader decodes them only for export. The volume's top directory keeps its owner and mode but not its own attributes, because Apple's formatter cannot add them to the root it creates. Host-directory volumes get no extended attributes. Sockets, FIFOs and devices are skipped. `nocopy` is not supported. A copy-up failure fails the create, as in Moby.

## References and lifecycle

Several managed containers may reference an ext4 disk, but only one may run at a time. Apple attaches the disk when a container's VM boots, and two Linux kernels must never mount the same filesystem. Starting a second container while another one using the disk is running returns HTTP 409 (`ext4 volume NAME is in use by running container OTHER; stop it before starting THIS`); this applies to `docker start`, `restart` and restart policies alike, and starts are serialized so two cannot race. Compose's recreate (create the replacement, stop the old container, start the new one) therefore works. Mounting the same disk at two destinations of one container still returns 409 at creation. Host-directory volumes remain available for simultaneous sharing.

Named disks survive container removal, including `docker rm -v`. Anonymous disks are removed by `docker rm -v` or automatic removal when unused. Gateway restart retains the backing and reference through schema-1 metadata; earlier mounts without a filesystem field decode as host shares. Native containers keep their disks attached while the gateway is offline. Creation failure rolls back newly allocated volume data after native container cleanup succeeds. A crash between native creation and metadata publication can still require manual cleanup.

New filesystems have no `lost+found` directory, so database initializers accept an empty one. Migrations of existing host-backed data, simultaneously running containers on one disk, online resizing and arbitrary driver options are unsupported. Bind mounts retain host permissions. Created/stopped archive requests still exclude mounted volumes; running guest exec or running-container copies can access their data. Avoid directly attaching, replacing or editing a backing disk outside DockAir.

## Verification

```sh
make check
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make check FILTER='nativeDockerLinuxVolumes|nativeAutomaticDatabaseVolume|nativeTestcontainersModules|nativeDockerAutomaticRemoval|nativeDockerCLI'
```

The Linux-volume native test checks an empty mount, numeric owner/mode changes, reading as the new owner, gateway recovery with a live VM, a second container whose start is refused while the first runs and succeeds after it stops, persistence after removal/recreation, read-only access and cleanup. `nativeAutomaticDatabaseVolume` creates a volume without options and runs PostgreSQL on it, which must initialize on the automatically chosen ext4 disk. The [database scenario](TESTCONTAINERS.md) exercises the unchanged default PostgreSQL/Redis data paths. General shared-database storage and power-loss recovery are not certified by these checks.
