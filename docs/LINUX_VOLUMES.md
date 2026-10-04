# Linux volume ownership

DockAir 0.17 creates new anonymous volumes as sparse journaled ext4 disks. This includes image-declared `VOLUME` paths and anonymous structured mounts. Guest root can change numeric owners and permission bits; PostgreSQL and Redis can initialize their default data directories. Existing anonymous volumes and ordinary named volumes keep their host-directory backing.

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

The `local` driver's supported options are `type=ext4` and optional `size`. Sizes are integer bytes or integers with K, M or G suffixes, interpreted in binary units, with either letter case. The request must be 64 MiB–64 GiB and aligned to 4096 bytes. The default is 1 GiB. This is the formatter's minimum content-capacity request: the 4 MiB ordered journal and 128 MiB block-group rounding can increase the logical disk size. Sparse disks consume host space as data is written; capacity does not reserve physical storage. Resizing existing volumes is unsupported.

`docker volume inspect` reports the requested options and the backing image at `~/.dockair/volumes/NAME/data.ext4` as `Mountpoint`. macOS cannot browse that path as a directory. Access files through the owning container. Native filesystem settings use cached block I/O and fsync synchronization. Backing files are private mode 0600 and are synced before volume metadata is published.

## References and lifecycle

An ext4 disk may be referenced by exactly one managed container, even if stopped or mounted read-only. A second reference returns HTTP 409 at creation; this includes two destinations in the same container. Remove the first container before attaching the volume elsewhere. This deliberately prevents independent Linux kernels from mounting the same filesystem concurrently. Host-directory volumes remain available for simultaneous sharing.

Named disks survive container removal, including `docker rm -v`. Anonymous disks are removed by `docker rm -v` or automatic removal when unused. Gateway restart retains the backing and reference through schema-1 metadata; earlier mounts without a filesystem field decode as host shares. Native containers keep their disks attached while the gateway is offline. Creation failure rolls back newly allocated volume data after native container cleanup succeeds. A crash between native creation and metadata publication can still require manual cleanup.

New filesystems are empty, including removal of the formatter's `lost+found` directory before first mount so database initializers accept the directory. Image-to-volume copy-up, migrations of existing host-backed data, multiple simultaneous container references, online resizing and arbitrary driver options are unsupported. Bind mounts retain host permissions. Created/stopped archive requests still exclude mounted volumes; running guest exec or running-container copies can access their data. Avoid directly attaching, replacing or editing a backing disk outside DockAir.

## Verification

```sh
make check
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make check FILTER='nativeDockerLinuxVolumes|nativeTestcontainersModules|nativeDockerAutomaticRemoval|nativeDockerCLI'
```

The Linux-volume native test checks an empty mount, numeric owner/mode changes, reading as the new owner, gateway recovery with a live VM, rejection of a second reference while stopped, persistence after removal/recreation, read-only access and cleanup. The [database scenario](TESTCONTAINERS.md) exercises the unchanged default PostgreSQL/Redis data paths. General shared-database storage and power-loss recovery are not certified by these checks.
