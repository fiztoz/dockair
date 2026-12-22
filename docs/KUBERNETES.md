# Local Kubernetes with DockAir

Apple Container can run a single-node Kubernetes cluster alongside DockAir. This page describes the Phase 5.1 check that it works. A pod can run an image built through DockAir **without publishing it or sharing the host image store**. Kubernetes is not part of the Docker API gateway.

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
2. A BusyBox client resolves the `web` Service and fetches a per-run value over HTTP from another pod. The Mac fetches the same value through the Kubernetes API pod proxy. This does **not** test direct localhost publishing, Ingress or LoadBalancer.
3. In build mode, Buildx receives a Dockerfile on stdin with an empty build context. It writes a single OCI archive containing a unique marker. The verifier copies only that archive to the test node via `container exec -i` and `ctr --namespace k8s.io images import --local --snapshotter native -`. A pod with `imagePullPolicy: Never` must print the marker. This relies on the tools and snapshotter in Apple's current node image, not a Kubernetes-standard image import API.
4. Teardown checks the cluster's name, creation date and single-node configuration before deletion. It checks for an orphan with `container inspect` (ordinary listings hide cluster nodes), then compares cluster identities and ordinary container IDs to the pre-create inventories. An ambiguous create, a replaced cluster or a failed inventory query is not permission to delete. Ctrl-C lets the current step finish and then tears down; pressing it again changes nothing. If the script is killed, inspect the printed name with `container cluster list` and `container inspect NAME` before any manual cleanup.

## Isolation and remaining work

The verifier gives the entire cluster lifecycle a single `KUBECONFIG` path in a private directory under a restrictive umask. It does not pre-create the file. It rejects a missing, empty, non-regular or group/world-accessible config and pins the context, config and cache for every cluster request. The directory is removed on exit. See [1.8.0 fixes](UPSTREAM.md#apple-container-180-adopted-in-source), [migration checks](VERIFICATION.md#apple-container-180-migration) and the [1.7.1 baseline](VERIFICATION.md#december-22-2026--phase-51-local-kubernetes).

Apple's [experimental cluster plugin](https://github.com/apple/container/blob/1.8.0/docs/cluster.md) runs containerd inside a VM **per node**, not per pod. Its optional `--shared-image-store` can expose all host images (including private ones) to node root and can shadow registry images. The verifier leaves it off. Multi-node image distribution, persistent storage and a per-pod CRI runtime are separate work.
