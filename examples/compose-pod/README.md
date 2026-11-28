# Compose pod example

This example runs stock PostgreSQL 17.6 Alpine and Python 3.12 Alpine images as two services in one opt-in LinuxPod. The services share loopback while retaining separate filesystems. The pod has no outbound network interface. A DockAir gateway using the same data directory exposes its members over the Docker socket.

Use an Apple Silicon Mac with Docker Compose, DockAir and the stock Apple Container service running. Load or pull the matching Linux/ARM64 images into the local store. The store also needs the matching vminit image and default ARM64 kernel. With the installed pod bundle, Python 3 is required but Swift and Go compilers are not needed at runtime. DockAir asks Apple Container to unpack any missing image snapshots. [Pod runtime prerequisites](../../runtime/pod/README.md)

Install the optional pod bundle as described in [Installation](../../docs/INSTALLATION.md#opt-in-to-linuxpod-from-an-installed-command), enter the example directory and generate a password. Keep that value for subsequent commands and existing database data.

```sh
cd examples/compose-pod
export POD_DB_PASSWORD="$(openssl rand -hex 24)"
dockair compose pod up
dockair compose pod status
```

To enable live database image replacement, use `dockair compose pod up --live-replacement` for the initial start. The bundle includes its manager; source builds require Go 1.22 or later. After preparing a compatible replacement image in the local store and changing the database image in Compose, run `dockair compose pod up` again. The provider gets a fresh image root and keeps its data volume when its mount layout is unchanged. To enable this mode for an existing pod, bring it down with its volume retained and start it with the option. [Runtime details](../../runtime/pod/README.md)

PostgreSQL may need time to initialize. Check its output with `dockair compose pod logs db` before trying the query. The app mounts the existing standard-library `stackdb` client and receives its PostgreSQL credentials through the Compose environment. The example configures PostgreSQL to require SCRAM authentication for TCP connections, including on `127.0.0.1`.

```sh
dockair compose pod exec app python -c 'from stackdb import connect_postgres
with connect_postgres() as db:
    print(db.execute("select 1"))'
```

The pod CLI can run a noninteractive command and show service output.

```sh
dockair compose pod exec app ls /workspace
dockair compose pod logs app
```

While the pod is running and Docker points to your DockAir gateway, you can use ordinary Docker commands for interactive work.

```sh
docker compose ps
docker exec -it "$(docker compose ps -q app)" sh
```

From this directory, the Dev Containers CLI can find the running editor using the included workspace configuration.

```sh
devcontainer up --workspace-folder .
devcontainer exec --workspace-folder . pwd
```

The command prints `/workspace`. Use `dockair compose pod down` to stop the VM and keep the named PostgreSQL volume for the next `up`. To remove that data as well, run the following command.

```sh
dockair compose pod down --volumes
```
