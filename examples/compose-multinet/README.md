# Compose with two networks

The `client` joins both `front` and `back` at creation. It reaches `web` by `frontend.internal` and `api` by `backend.internal`. The web and API services each join one network; their DNS replies contain only names on that network.

With DockAir running and `DOCKER_HOST` configured, run from this directory:

```sh
docker compose up -d --wait
docker compose exec -T client wget -qO- http://frontend.internal:8080/
docker compose exec -T client wget -qO- http://backend.internal:8080/
docker compose exec -T web nslookup backend.internal # expected NXDOMAIN
docker compose down --timeout 1
```

To run this project with DockAir's Compose engine, use `dockair compose up -d --wait`,
then `dockair compose exec -T client wget -qO- http://frontend.internal:8080/`.
The response is `frontend-ready`. The same request to `backend.internal` returns
`backend-ready`. Remove the example with `dockair compose down`.

The example uses three 256 MiB workload VMs and two 256 MiB CoreDNS helpers. The client exits after five minutes. DNS changes take a few seconds to propagate. DNS visibility does not provide a firewall or prevent a workload from forwarding traffic.

DockAir supports up to four DockAir-created networks selected when a container is created. Apple Container 1.7.1 cannot change an existing container's network attachments through its public API. Recreate the container when changing its network list; `docker network connect` and `disconnect` return an explicit unsupported error.
