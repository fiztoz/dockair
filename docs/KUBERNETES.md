# Local Kubernetes with DockAir

Apple Container can run a single-node Kubernetes cluster alongside DockAir, or one with a dedicated worker. The `dockair k8s` command creates, lists and deletes such clusters, each with a private kubeconfig (Phase 5.2), opens their Services on `127.0.0.1` (Phase 5.3), copies local images into them (Phase 5.4) and restarts stopped clusters (Phase 5.5). A pod can run an image built through DockAir **without publishing it or sharing the host image store**. Kubernetes is not part of the Docker API gateway.

## Manage clusters

```sh
dockair k8s create --name dev              # one node, 2 CPUs and 3 GiB
dockair k8s create --name big --cpus 4 --memory 8g
dockair k8s list
dockair k8s status dev
export KUBECONFIG="$(dockair k8s kubeconfig dev)"
kubectl get nodes
dockair k8s load dev myapp:dev             # run a local image without a registry
dockair k8s forward dev web 8080:80        # Service "web" at http://127.0.0.1:8080
dockair k8s start dev                      # after a reboot
dockair k8s delete dev
```

`create` may download Apple's node image and takes about a minute on a cached host. Each cluster is one microVM, or two with `--workers 1`; set `--cpus` and `--memory` for the control plane (minimum 2 CPUs and 2 GiB). The worker gets 2 CPUs and 2 GiB of its own. Names use 1–63 lowercase letters, digits and internal hyphens. The gateway does not need to run.

**Ownership.** Records live in `DATA_DIR/k8s/clusters.json`, so a cluster belongs to one DockAir data directory; `--data-dir` selects another. DockAir never adopts a cluster created by the `container` CLI or by another data directory. A record stores the native cluster and node creation times, and the worker's when there is one. `delete` runs only while they all still match, with no unexpected worker nodes; `status` reports `changed`, `unconfirmed`, `missing` or `different-runtime` otherwise. Ctrl-C during `create` (or closing the terminal) waits for Apple's command to finish and then deletes the new cluster. If DockAir itself is killed, inspect `dockair k8s status NAME` and `container cluster list` before retrying or removing anything by hand. `list`, `status` and `kubeconfig` work while a `create` is running.

**Kubeconfig.** Each cluster's administrator credentials are written to `DATA_DIR/k8s/<native name>.yaml` with owner-only permissions. `dockair k8s kubeconfig` prints that path; your `~/.kube/config` and current context are never modified. Treat the file like a password: anyone who can read it controls the cluster. Apple publishes the API server on all of the Mac's interfaces (`0.0.0.0`, first free port from 6445), so other machines on your network can reach that port. They still need these credentials.

**Proxies.** `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` (either case) in your environment reach the node, which pulls its own images. A proxy at `127.0.0.1` on the Mac does not work from inside the node. No other variables are passed on.

**Limits.** One node, or one node with a single dedicated worker (`--workers 1`); host image sharing stays off. [Two-node recovery](#add-a-dedicated-worker) supports a stopped worker or both nodes stopped. Deleting a cluster deletes its workloads. [Local HTTP Ingress](#route-local-http-with-ingress) is opt-in. External load balancer addresses and clusters with several workers are not covered.

## Run an offline job in a separate VM

**Experimental since 0.24.0.** A normal Pod runs inside its node VM. The following command instead creates a scheduling-gated Pod in the default namespace and runs the specified command in a separate Apple VM on the Mac. No cluster-submitted command is accepted and there is no fallback to a worker. Use a trusted development cluster and a separate data directory. The example builds from source; with the 0.24.0 release, omit the build and set `da=dockair`. Do not let an older CLI rewrite its receipts.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun swift build --product dockair
(
  set -eu
  export DOCKAIR_HOME="$(mktemp -d /tmp/da-job.XXXXXX)"
  echo "Keep this directory for recovery: $DOCKAIR_HOME"
  da=.build/debug/dockair
  "$da" k8s create --name lab
  cfg=$("$da" k8s kubeconfig lab)
  test -s "$cfg"
  "$da" k8s isolated-run lab probe docker.io/library/python:3.12-alpine /bin/cat /proc/sys/kernel/random/boot_id
  kubectl --kubeconfig="$cfg" get pod probe -o jsonpath='{.status.phase}{"\n"}'
  "$da" k8s delete lab
)
```

One foreground job per cluster, one container, one CPU and 512 MiB. Use a unique DNS label and an absolute guest executable. The Apple host image store is used, not the node store; the host may pull an image. Prefer a digest for repeatability. The VM has no network or DNS, host bind mounts or service account token. The full command is visible in the Pod; **do not put secrets in arguments**. Output goes to the terminal. The CLI returns the exit code and records Running, Succeeded or Failed in Pod status. The unbound Pod remains for inspection. This is not CRI, a RuntimeClass, or a scheduler: no CNI, Kubernetes volumes, Services, Kubernetes logs/exec, automatic restarts or resource accounting. Do not remove the scheduling gate or manually bind the Pod.

### Scheduling and runtime classes

**Unreleased:** DockAir rejects an isolated Pod if admission adds a `runtimeClassName`, changes `schedulerName: dockair-isolated`, removes or changes the sole `dockair.local/isolated` gate, or binds the Pod. Rejection of the create response happens before DockAir records a job or creates a VM. The API server may already have stored the Pod. Inspect it with the cluster's explicit kubeconfig and check admission policies before trying again. Do not remove the gate to get past the error.

The gate delays scheduling. The scheduler name does not install a scheduler, and a RuntimeClass only selects a handler that must already work on the node. Neither authorizes host execution. DockAir runs only the command submitted locally through `isolated-run`; it does not watch the cluster for work or fall back to node execution. Use trusted development clusters: a privileged actor can bind a Pod independently of DockAir.

### Keep data across isolated jobs

**Unreleased, source build only.** Use an existing disposable cluster, the same private `DOCKAIR_HOME` and a fresh Pod name for each job. The optional disk belongs to this cluster, not to an individual Pod. Without `--volume` the VM still has no data mount.

```sh
da=.build/debug/dockair
image=docker.io/library/python:3.12-alpine
"$da" k8s isolated-volume create lab cache
"$da" k8s isolated-volume list lab
"$da" k8s isolated-run --volume cache lab writer "$image" /bin/sh -c 'echo hello > /data/value && sync'
"$da" k8s isolated-run --volume cache lab reader "$image" /bin/cat /data/value
```

Expect `hello` in the second VM. The volume name must be 1–63 lowercase letters, digits or internal hyphens. DockAir accepts one named, writable 1 GiB Apple ext4 disk at `/data`, never a host path. This is not a PVC, a node directory or a Docker volume. Use it only for jobs that trust each other. Sync important writes before exiting; there is no replication or backup.

Job completion and `isolated-clean` preserve the disk. **Only when the data is disposable**, run `"$da" k8s isolated-volume delete lab cache`. This permanently destroys its contents. Finish or clean any pending job first. Recorded volumes block cluster deletion. Do not downgrade or use older CLIs to rewrite cluster records while volumes exist.

After an interrupted operation, inspect `isolated-volume list`. A `missing` disk cannot be mounted; explicit deletion can clear its record after confirming absence. For `unverified`, inspect the listed native ID and preserve the ownership file. DockAir will not adopt or delete a disk whose identity it cannot verify. Avoid concurrent native volume changes or pruning: Apple attaches and deletes by name.

### Read a running job’s output

**Unreleased, source build only.** Start a long-running job with the checkout CLI. For example, with an existing disposable cluster named `lab`:

```sh
.build/debug/dockair k8s isolated-run lab ticker docker.io/library/python:3.12-alpine   /bin/sh -c 'for i in 1 2 3 4 5 6; do echo "$i"; sleep 5; done'
```

In a second terminal, use the same `DOCKAIR_HOME` and checkout. Once the Pod is Running:

```sh
.build/debug/dockair k8s isolated-logs lab ticker
.build/debug/dockair k8s isolated-logs lab ticker --tail 2 --follow
```

The first command prints a snapshot. The second prints the last two lines and follows new bytes. Use `--tail 0 -f` for new output only. Ctrl-C in the reader leaves the job running. Treat the raw combined output as untrusted. This reads the VM log, not `kubectl logs`. Start the reader before the VM exits: cleanup removes the log, even though the Pod remains.

### Run a command inside a running job

**Unreleased, source build only.** While the ticker above is running, use another terminal with the same checkout and `DOCKAIR_HOME`:

```sh
.build/debug/dockair k8s isolated-exec lab ticker /bin/cat /proc/sys/kernel/random/boot_id
printf 'hello\n' | .build/debug/dockair k8s isolated-exec -i lab ticker /bin/cat
```

Use an absolute guest executable. Arguments after the executable are passed through, not interpreted by a host shell. Only `-i` attaches stdin. There is no TTY. Output and errors go to separate streams; the CLI returns the guest command’s exit code. This is local access to the same offline VM, not `kubectl exec`. The command inherits the job’s guest user, environment and working directory. It can modify the workload and its files, so run only trusted commands and do not pass secrets.

The original foreground runner must still be active. Ctrl-C requests termination of the exec process, not the job or its entire process tree. A lost connection can leave the outcome unknown. Inspect the job before retrying anything with side effects.

### Forward a port to an isolated job

**Unreleased, source build only.** On an existing disposable cluster, start a service in a new isolated job. The example serves an empty directory rather than the guest filesystem:

```sh
.build/debug/dockair k8s isolated-run lab web docker.io/library/python:3.12-alpine /bin/sh -c 'mkdir /tmp/demo && exec /usr/local/bin/python3 -m http.server 8080 --bind 127.0.0.1 --directory /tmp/demo'
```

Once the service is listening, run this in a second terminal with the same checkout and `DOCKAIR_HOME`:

```sh
.build/debug/dockair k8s isolated-forward lab web :8080
```

Use the printed host port with `curl --noproxy '*' http://127.0.0.1:HOST_PORT/`. Use `18080:8080` for a fixed host port or `8080` for the same port on both sides. The announcement confirms the host listener, not guest readiness. Ctrl-C in the forwarding terminal stops the forward, not the original job. Stop the original job separately when finished.

The listener is **not authenticated**. Other local processes can reach this guest service. Use only trusted development workloads. Each accepted connection runs a helper using `/usr/local/bin/python3` (Python 3.8+ with the standard library) in the VM. It connects only to guest IPv4 loopback. One connection runs at a time; a long-lived client can block the next. A failed helper ends the forward without replay. No guest network adapter, DNS, outbound access, Service, CNI or Kubernetes port-forward API is added.

**Interrupted run:** use the same CLI version and set DOCKAIR_HOME to the printed directory. Interrupt the original CLI first. Run `.build/debug/dockair k8s status lab`, then `.build/debug/dockair k8s isolated-clean lab`. Recovery removes only a verified VM and never reruns it. The 0.25.0 CLI saves a known exit code before cleanup. If cleanup fails, `isolated-clean` uses that receipt to finish the original Pod as `Succeeded/ExitCode0` or `Failed/ExitCodeN` for a nonzero code. Without a saved result (including 0.24.0 receipts), an unfinished Pod becomes `Failed/Interrupted`. Already terminal Pods keep their status. A deleted or replacement UID is not patched. Cluster deletion is blocked while a receipt remains. If the API is unavailable, restore cluster availability first. An interruption before recording the Pod UID may leave only a gated Pod. If creation was ambiguous and the creation time is missing, or identity changed, do not delete by name or discard the receipt. Inspect the native inventory and Pod UID manually. Do not run external native mutations concurrently: Apple does not support conditional deletion by creation date.

### Recover an isolated job after a cluster outage

**Unreleased:** A worker outage alone need not stop the separate job VM. If the control plane becomes unavailable, DockAir can no longer verify the Pod. The VM and attached sessions can end before DockAir can update Pod status. A stale Running Pod is not proof that its VM still exists.

Use the original private `DOCKAIR_HOME` and the same CLI build. After the foreground runner exits, check the cluster first. If an owned worker or both nodes stopped, use `doctor --repair` to resume startup, including after an interrupted `start`. Do not use repair to override ownership errors. Once the API is healthy, finish cleanup and check the disk:

```sh
da=.build/debug/dockair
"$da" k8s status lab
"$da" k8s doctor lab
# Only to restart stopped nodes in this owned cluster:
"$da" k8s doctor lab --repair
# After a successful health check:
"$da" k8s isolated-clean lab
"$da" k8s isolated-volume list lab
```

Cleanup does not replay the job or delete its disk. Inspect the result and application data before submitting new work. A verified disk identifies the original volume; it does not guarantee that unsynced writes survived.

## Check cluster health

`dockair k8s doctor dev` runs one read-only check. Unlike `status`, it exits nonzero when a check fails and identifies the first failing stage. It checks ownership, node VM state, unfinished recovery, private kubeconfig file permissions, the API server's `/readyz` response and a Ready DNS Pod from the current boot. With a worker, it also checks registration, boot ID, InternalIP, both cross-node Pod routes and the worker's kube-proxy Pod. It does not run a DNS query, test application traffic or validate kubeconfig credentials. It uses the node's kubectl, never your default context.

If a node stopped or recovery was interrupted, run `dockair k8s doctor dev --repair`. This explicitly runs the same recovery as `dockair k8s start dev`, then checks health again. It can boot nodes and update kube-proxy or the worker endpoint, even if you have not run a check first. It does not recreate a cluster, install missing DNS components, restore a missing kubeconfig or override ownership checks. A cluster without a matching DNS Pod can pass `start` but will fail `doctor`.

## Start a cluster after a reboot

A cluster runs until it is deleted or Apple's service stops, for example when the Mac restarts. `dockair stop` does not affect it. `container start` cannot start it again, because Apple Container 1.8.0 hides cluster nodes from that command. For a two-node cluster, see [dedicated worker recovery](#add-a-dedicated-worker) below.

```sh
container system start --disable-kernel-install --timeout 30
dockair k8s start dev
```

Once Apple's service runs, `dockair k8s list` shows the cluster as `stopped`. `start` reuses each node's disk and the same kubeconfig. It returns when the API server and cluster DNS answer, about 40 seconds after the boot. On a running cluster it only makes the same checks and repair. Clusters do not start on their own, and open forwards must be started again. We tested both forced guest shutdowns and abrupt termination of disposable VMs with Apple's service running. A real Mac reboot has not been tested.

**What survives a power loss.** Recent writes can still be in memory when a VM stops. `create`, `load` and `start` flush each node's disk before they report success. DockAir does not control later image pulls by Kubernetes: if power fails soon after a pull, the image can stay listed while its files are empty, and its pods fail with `exec format error`. Prefer `load`, or run `container exec NATIVE_NAME sync` after a pull that matters; `dockair k8s status` prints the native names. Applications must sync their own data, as databases do. DockAir 0.22.2 and older did not request these node flushes.

**Single-node repair.** The node can get a new address when it starts. Apple updates the node's files, but not the API server address that kube-proxy keeps in the `kube-proxy` ConfigMap, and without it Services and cluster DNS stay down. `start` sets that address to `127.0.0.1` and restarts kube-proxy once, through the annotation `dockair/api-server` on its DaemonSet's pod template. Later starts need no change. A cluster without that ConfigMap is left alone.

Like `delete`, `start` runs only while the recorded cluster and its nodes still match. Ctrl-C stops the waiting, not the node; run `start` again to finish the repair and the checks. If another program listens on the cluster's API port on all interfaces, `start` fails and leaves the cluster stopped. A program that listens there on `127.0.0.1` only is not detected, and `kubectl` on the Mac then reaches that program instead of the cluster.

## Add a dedicated worker

`--workers 1` creates a second microVM next to the control plane: 2 CPUs, 2 GiB of memory and its own image store. Apple Container then taints the control plane, so ordinary pods run on the worker, and `kubectl get nodes` lists both. The cluster keeps one private kubeconfig.

```sh
dockair k8s create --name dev --workers 1   # control plane (2 CPUs, 3 GiB) and one worker (2 CPUs, 2 GiB)
dockair k8s status dev                      # names the worker too: "Worker: <native name>-worker-1"
dockair k8s load dev myapp:dev              # copies the image into both VMs
```

`load` and `forward` work as on a single node. Other worker counts are refused. Use the [dynamic provisioner](#provision-a-volume-on-demand) for a volume pinned to the worker. The static example is for single-node clusters only.

**Recover a stopped worker.** If `dockair k8s status dev` says `degraded` and only the worker has stopped, run `dockair k8s start dev`. The control plane and API server must still be running. DockAir boots the existing worker disk and checks that Kubernetes reports the current boot and address. It waits for pod routes in both directions, kube-proxy on the worker and cluster DNS. These checks assume the default kindnet, kube-proxy and CoreDNS supplied by Apple Container. You can repeat `start` after an interrupted wait. It does not restart a running VM or change the proxy configuration.

**Recover both nodes.** When both VMs are stopped, use the same `dockair k8s start dev` command. DockAir starts the control plane first and verifies its API at the current address. If that address changed, it updates the shared kube-proxy endpoint and rolls its DaemonSet. It boots the worker, updates only the server address in the worker's `/etc/kubernetes/kubelet.conf` and restarts kubelet when needed. The Mac's private kubeconfig stays the same. Repeat `start` to finish an interrupted recovery.

This requires a cluster created with a DockAir build that records the control-plane address. Do not manage the same data directory with DockAir 0.22.2 or older while it holds a two-node cluster: when an older version creates or deletes any cluster, it drops the worker from the ownership record, and the newer one then reports `changed` and refuses to start or delete that cluster. DockAir refuses to guess that address for older clusters, overwrite an unexpected endpoint, or boot only the control plane while its worker is still running. Both-node recovery was tested by killing both VM processes, not by rebooting the Mac or stopping Apple's service.

## Keep data across pod replacement and node restarts

On a **new single-node development cluster**, use a static volume and claim. [volume.yaml](../examples/kubernetes/volume.yaml) reserves the PV for the `default/dockair-data` claim and binds it without a StorageClass. [client.yaml](../examples/kubernetes/client.yaml) mounts the claim at `/data`. Run from the checkout root with a real `kubectl`:

```sh
(
set -eu
dockair k8s create --name storage
config="$(dockair k8s kubeconfig storage)"
test -s "$config"
export KUBECONFIG="$config"
kubectl create -f examples/kubernetes/volume.yaml
kubectl wait --for=jsonpath='{.status.phase}'=Bound pvc/dockair-data --timeout=60s
kubectl create -f examples/kubernetes/client.yaml
kubectl wait --for=condition=Ready pod/storage-client --timeout=90s
kubectl exec storage-client -- sh -c 'echo hello > /data/marker && sync'
kubectl delete pod/storage-client --grace-period=1
kubectl create -f examples/kubernetes/client.yaml
kubectl wait --for=condition=Ready pod/storage-client --timeout=90s
kubectl exec storage-client -- cat /data/marker   # hello
kubectl delete pod/storage-client --grace-period=1
)
```

`hostPath` points into the Linux **node VM**, not your Mac or a Docker volume. Use this pattern only with trusted pods and a dedicated path. The declared 16 MiB is for claim matching, not a disk quota. `Retain` keeps the files on that node when a claim is released; it does not back them up. After a reboot use `dockair k8s start storage`. When finished, `dockair k8s delete storage` destroys the node and **all** its data.

The opt-in `nativeKubernetesStartAfterPowerLoss` test replaces the writer with a new reader, then repeats the read after each of two forced shutdowns of a temporary node. It checks both the claim UID and a marker unique to that run.

## Provision a volume on demand

A new Apple Container 1.8.0 node has no StorageClass. To provision a directory for each claim instead of writing a PV manifest, use the optional [controller and StorageClass](../examples/kubernetes/dynamic/provisioner.yaml) on a **fresh, trusted development cluster** with one node or a dedicated worker. This is an alternative to the static example, not an upgrade to its claim. Both examples use the name `default/dockair-data`.

The manifest runs [Rancher Local Path Provisioner v0.0.39](https://github.com/rancher/local-path-provisioner/releases/tag/v0.0.39) and BusyBox 1.37.0, pinned by image digest. It can manage PVs cluster-wide and create helper pods in `dockair-storage`. Helpers run as root to create and remove directories under `/var/lib/dockair/dynamic` **inside the node VM**, without a service account token. Use only trusted workloads; this isn't tenant isolation, a disk quota, a backup or storage shared between nodes.

For a two-node cluster, add `--workers 1` to the create command below. The first consumer runs on the worker. The provisioner creates the directory on that VM and sets node affinity on the PV, so later consumers must run there too. The same disk survives a restart of both VMs. Losing the worker disk loses the data; the control plane has no replica.

From the checkout root, with a real `kubectl`:

```sh
(
set -eu
dockair k8s create --name dynamic
config="$(dockair k8s kubeconfig dynamic)"
test -s "$config"
export KUBECONFIG="$config"
kubectl create -f examples/kubernetes/dynamic/provisioner.yaml
kubectl -n dockair-storage rollout status deployment/provisioner --timeout=90s
kubectl create -f examples/kubernetes/dynamic/claim.yaml
kubectl get pvc dockair-data   # Pending until a pod uses it
kubectl create -f examples/kubernetes/client.yaml
kubectl wait --for=condition=Ready pod/storage-client --timeout=90s
kubectl get pvc dockair-data   # Bound, with a generated PV
kubectl exec storage-client -- sh -c 'echo hello > /data/marker && sync'
kubectl delete pod/storage-client --grace-period=1
)
```

The [claim](../examples/kubernetes/dynamic/claim.yaml) requests `storageClassName: dockair-local` and does not name a PV. This class is **not the default**. With [WaitForFirstConsumer](https://kubernetes.io/docs/concepts/storage/storage-classes/#volume-binding-mode), waiting for `Bound` before creating the pod would stall. To read the marker, create the client again or use the Helm example below with cluster name `dynamic` instead of `storage`.

**Deleting the claim deletes its data**, unlike the static example. Remove consumers first. Leave the controller running until the PV is gone:

```sh
(
set -eu
config="$(dockair k8s kubeconfig dynamic)"
test -s "$config"
export KUBECONFIG="$config"
pv="$(kubectl get pvc dockair-data -o jsonpath='{.spec.volumeName}')"
test -n "$pv"
kubectl delete pvc dockair-data --timeout=60s
kubectl wait --for=delete "pv/$pv" --timeout=60s
)
```

Deleting the disposable cluster with `dockair k8s delete dynamic` removes the entire node and the add-on. Ordinary `dockair k8s create` does not install the controller.

## Use Helm with a private kubeconfig

Helm talks directly to Kubernetes. The [example chart](../examples/kubernetes/volume-reader) installs a Deployment and a ClusterIP Service, not a provisioner. First run either storage example and keep its cluster. The commands below use `storage` for the static example; substitute `dynamic` for the dynamic one. The chart mounts the existing claim read-only and serves a copy of the marker with a configurable prefix. Use a new release named `reader` in the default namespace.

```sh
(
set -eu
config="$(dockair k8s kubeconfig storage)"
test -s "$config"
export KUBECONFIG="$config"
chart=examples/kubernetes/volume-reader
helm install reader "$chart" -n default --wait
kubectl -n default exec deployment/reader -- wget -qO- http://reader/   # first hello
helm upgrade reader "$chart" -n default --set-string prefix=second --wait
kubectl -n default exec deployment/reader -- wget -qO- http://reader/   # second hello
helm rollback reader 1 -n default --wait
kubectl -n default exec deployment/reader -- wget -qO- http://reader/   # first hello
helm uninstall reader -n default --wait
)
```

Uninstall removes the Deployment and Service but leaves the claim and data intact. Delete the disposable cluster with `dockair k8s delete storage` (or `dockair k8s delete dynamic`) when you no longer need it. The chart does not request its own volume or test ingress or cloud load balancers.

To run the power-loss and Helm checks together, supply paths to real client binaries, not shell wrappers. Each test creates and deletes its own cluster and uses private kubectl and Helm directories:

```sh
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_K8S=1 \
  DOCKAIR_TEST_KUBECTL=/opt/homebrew/bin/kubectl DOCKAIR_TEST_HELM=/opt/homebrew/bin/helm \
  make test-native FILTER=nativeKubernetesStartAfterPowerLoss

# Separate opt-in: install the external controller on another disposable node.
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_DYNAMIC_STORAGE=1 \
  DOCKAIR_TEST_KUBECTL=/opt/homebrew/bin/kubectl DOCKAIR_TEST_HELM=/opt/homebrew/bin/helm \
  make test-native FILTER=nativeKubernetesDynamicStorage

# Keep the Helm reader installed while both VMs lose power. Requires Helm.
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_K8S_STORAGE=1 \
  DOCKAIR_TEST_KUBECTL=/opt/homebrew/bin/kubectl DOCKAIR_TEST_HELM=/opt/homebrew/bin/helm \
  make test-native FILTER=nativeKubernetesTwoNodeStorage
```

## Run a local image

```sh
docker build -t myapp:dev .
dockair k8s load dev myapp:dev                     # one or more images by name and tag
kubectl create deployment myapp --image=myapp:dev

# After a rebuild
docker build -t myapp:dev . && dockair k8s load dev myapp:dev
kubectl rollout restart deployment/myapp
```

`load` copies images from the local store, the one `docker images` lists, into the cluster node and into the dedicated worker when there is one, so a pod can run on either. It then checks that Kubernetes resolves each name to the same image. Running pods keep the image they started with until they are replaced. The gateway does not need to run.

**Tags.** Kubernetes pulls `:latest`, or an image with no tag, from a registry every time and ignores the loaded copy. Use another tag, or set `imagePullPolicy: IfNotPresent` or `Never` on the container.

**Limits.** Only `linux/arm64` content is copied, and an image without it is refused. Digest references and image IDs are refused: the copy holds one platform, so its digest differs from the local one. The archive is staged under `DATA_DIR/k8s`, which needs free space for the images. The node keeps a full copy of every layer, so an image takes more disk there than in the local store. Ctrl-C stops the copy. If DockAir is killed while it writes the archive, delete the leftover `DATA_DIR/k8s/archive-*` directory by hand.

## Reach Services from the Mac

```sh
dockair k8s forward dev web 8080:80            # 127.0.0.1:8080 to port 80 of Service web
dockair k8s forward dev web :80                # pick a free port and print it
dockair k8s forward dev api 9000 -n backend    # port 9000 on both sides, namespace backend
```

The command prints `Forwarding 127.0.0.1:8080 -> default/web:80` once the port is open and runs until you press Ctrl-C. Run several for several ports. `dockair k8s status` lists the open ones, and `dockair k8s delete` closes them before it deletes the cluster.

Unlike `kubectl port-forward`, which stays on one pod and ends with it, connections go through the Service: they reach any ready pod and survive restarts and rollouts. Kubernetes may take a moment to activate a new temporary node port. For the first two seconds after opening the forward, DockAir retries refused TCP handshakes to that port without replaying any client data. If no pod is ready, connections can still close without a response. If the Service is deleted, its port changes or the cluster stops, the command ends with an error at the next connection attempt.

**What it changes in the cluster.** The Mac can reach a node's own address but has no route to cluster addresses; adding one needs root.

- A Service that already has a node port (`NodePort`, and `LoadBalancer` by default) is used as is.
- Any other Service gets a temporary `NodePort` Service in the same namespace, named `dockair-forward-<id>` and labeled `app.kubernetes.io/managed-by=dockair`, with the same selector. It is removed when the forward ends. The original Service owns it, so Kubernetes removes it if the original is deleted. If the forwarding process is killed, the next `forward` for that cluster removes it. Later changes to the original's selector do not carry over; restart the forward.

**Exposure.** DockAir listens on `127.0.0.1` only. As with any `NodePort`, the node port is also open on the node's own address, which the Mac and other containers on Apple's default network can reach.

**Limits.** TCP only. Services without a selector (including `ExternalName`) are refused. macOS reserves loopback ports below 1024 for root. A connected corporate VPN can block Mac-to-node traffic, and forwarded connections then fail.

## Open a local LoadBalancer

**Unreleased.** For an existing `type: LoadBalancer` Service, run one foreground command for all its ports:

```sh
# Choose a free loopback port for each Service port, including 80 and 443.
dockair k8s load-balancer dev web -n apps --ephemeral
# Or match the Service ports when all are 1024 or higher and available.
dockair k8s load-balancer dev api
```

Use the printed `127.0.0.1` addresses, not the NodePorts. Each connection goes through the existing NodePort to Kubernetes, which selects the backend. The announcement means the listeners are open, not that a Pod is ready. Other local processes can connect; DockAir does not authenticate them. Use trusted development clusters only.

The Service must have a selector, 1–16 distinct TCP ports with allocated NodePorts, Cluster external traffic policy, no load balancer class and no source ranges. Mixed protocols, a missing NodePort or a busy host port fail the entire command. For one custom port mapping or a Service without NodePorts, see [single-port forwarding](#reach-services-from-the-mac).

`dockair k8s status dev` lists each mapping. Ctrl-C or cluster deletion closes the group. A change to the Service UID or spec, deletion, a changed node address or a failed verification also ends the command. Inspect the Service before restarting. Changes to backend Pods alone do not require a restart.

This command creates no companion Service, installs no controller and changes no routes, DNS, firewall or Kubernetes status. **EXTERNAL-IP can remain pending.** The loopback addresses work only on this Mac.

## Route local HTTP with Ingress

Use this [Traefik controller](../examples/kubernetes/ingress/controller.yaml) and [two-route demo](../examples/kubernetes/ingress/demo.yaml) on a **fresh, trusted development cluster**. They are optional: DockAir does not install an Ingress controller by default.

In one terminal, from the checkout root:

```sh
(
set -eu
dockair k8s create --name routes
config="$(dockair k8s kubeconfig routes)"
test -s "$config"
export KUBECONFIG="$config"
kubectl create -f examples/kubernetes/ingress/controller.yaml
kubectl create -f examples/kubernetes/ingress/demo.yaml
kubectl -n dockair-ingress rollout status deployment/traefik --timeout=90s
kubectl -n dockair-ingress rollout status deployment/demo --timeout=90s
kubectl -n dockair-ingress get service traefik
dockair k8s forward routes traefik 8080:80 -n dockair-ingress
)
```

**`EXTERNAL-IP: <pending>` is expected.** There is no cloud load balancer. DockAir forwards the Service's TCP port to the Mac without assigning an address or updating Ingress status. The controller's `LoadBalancer` Service gets a NodePort by default. That port remains reachable on the node's own address even after you stop the loopback forward.

In another terminal, send the hostname in the HTTP request. No DNS, `/etc/hosts` or privileged port changes are needed:

```sh
curl -q --noproxy '*' -H 'Host: demo.test' http://127.0.0.1:8080/             # site
curl -q --noproxy '*' -H 'Host: demo.test' http://127.0.0.1:8080/api/version  # v1
curl -q --noproxy '*' -i http://127.0.0.1:8080/                              # HTTP 404
```

The controller may take a moment to observe the Ingress. The longest matching path selects one of two named ports on the `demo` Service. Press Ctrl-C in the first terminal to close the forward. When finished, `dockair k8s delete routes` removes the entire disposable cluster.

**Scope.** [Traefik v3.8.3](https://github.com/traefik/traefik/releases/tag/v3.8.3) watches class `dockair-http` in `dockair-ingress`. Its service account can list and watch nodes and IngressClasses cluster-wide, and Services, EndpointSlices, Ingresses and **Secrets** in that namespace. Keep unrelated workloads and credentials out of it. This example tests HTTP, not TLS, external addresses or a public endpoint.

To repeat the routing checks on a new private node, including a second pass [without an allocated NodePort](https://kubernetes.io/docs/concepts/services-networking/service/#disabling-load-balancer-nodeport-allocation):

```sh
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_INGRESS=1 \
  DOCKAIR_TEST_KUBECTL=/opt/homebrew/bin/kubectl make test-native FILTER=nativeKubernetesLifecycle
```

## Run the verification probe

Use an Apple Silicon Mac with a running Apple Container service, Bun and a real `kubectl` executable. Prefer a client matching the node image (Kubernetes 1.35). Set `DOCKAIR_TEST_KUBECTL` and `DOCKAIR_TEST_RUNTIME` to executable paths if your shell uses wrappers. The probe checks for matching CLI and server versions. The standalone check passed on **1.7.1** and **1.8.0**. The optional DockAir build path in this checkout requires **1.8.0**; use a matching gateway.

```sh
# Apple cluster only; no Docker gateway or builder required.
DOCKAIR_TEST_K8S=1 make test-k8s

# Also build and execute one local ARM64 image (1.8.0 only).
DOCKAIR_TEST_K8S=1 DOCKAIR_TEST_K8S_BUILD=1 make test-k8s
```

The second command needs a running DockAir gateway, a `dockair` Docker context at `~/.dockair/docker.sock` and its Buildx Docker driver. It can start the shared builder and leave build cache behind. The script does not stop it or prune shared state. `make check` only runs the offline tests.

Both commands allocate one temporary 2-CPU, 3-GiB node. Allow network access for Apple's pinned `kindest/node` image, cluster components and BusyBox; the optional build uses Alpine 3.22. A registry is **not** needed to transfer the locally built result. Pulled host images stay cached. Avoid concurrent inventory changes during the check.

## What passing means

1. `container cluster create` provisions a uniquely named node. The test verifies the node is Ready, measures elapsed time including any pulls, and checks the Kubernetes node name. It reports a single `container stats` memory sample, not host RSS or a peak.
2. A BusyBox client resolves the `web` Service and fetches a per-run value over HTTP from another pod. The Mac fetches the same value through the Kubernetes API pod proxy. This does **not** test `dockair k8s forward`, Ingress or LoadBalancer; the native test `nativeKubernetesLifecycle` covers forwarding.
3. In build mode, Buildx receives a Dockerfile on stdin with an empty build context. It writes a single OCI archive containing a unique marker. The verifier copies only that archive to the test node via `container exec -i` and `ctr --namespace k8s.io images import --local --snapshotter native -`. A pod with `imagePullPolicy: Never` must print the marker. This relies on the tools and snapshotter in Apple's current node image, not a Kubernetes-standard image import API.
4. Teardown checks the cluster's name, creation date and single-node configuration before deletion. It checks for an orphan with `container inspect` (ordinary listings hide cluster nodes), then compares cluster identities and ordinary container IDs to the pre-create inventories. An ambiguous create, a replaced cluster or a failed inventory query is not permission to delete. Ctrl-C lets the current step finish and then tears down; pressing it again changes nothing. If the script is killed, inspect the printed name with `container cluster list` and `container inspect NAME` before any manual cleanup.

## Isolation and remaining work

The verifier gives the entire cluster lifecycle a single `KUBECONFIG` path in a private directory under a restrictive umask. It does not pre-create the file. It rejects a missing, empty, non-regular or group/world-accessible config and pins the context, config and cache for every cluster request. The directory is removed on exit. See [1.8.0 fixes](UPSTREAM.md#apple-container-180-adopted-in-source), [migration checks](VERIFICATION.md#apple-container-180-migration) and the [1.7.1 baseline](VERIFICATION.md#december-22-2026--phase-51-local-kubernetes).

Apple's [experimental cluster plugin](https://github.com/apple/container/blob/1.8.0/docs/cluster.md) runs containerd inside a VM **per node**, not per pod. Its optional `--shared-image-store` can expose all host images (including private ones) to node root and can shadow registry images. The verifier and `dockair k8s` leave it off. Multi-node image distribution and a per-pod CRI runtime are separate work.
