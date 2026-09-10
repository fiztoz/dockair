# Compose with service DNS

This example runs an HTTP server and a reader on a default Compose network. The reader checks `http://web:8080/`; the server also has the alias `api.internal`. No host ports are published.

With DockAir running and your Docker endpoint set:

```sh
docker compose -p dockair-dns -f examples/compose-dns/compose.yaml up -d --wait
docker compose -p dockair-dns -f examples/compose-dns/compose.yaml exec -T reader wget -qO- http://api.internal:8080/
docker compose -p dockair-dns -f examples/compose-dns/compose.yaml down
```

The request prints `dns-ready`. Health checks tolerate the few seconds needed to publish new DNS records. The reader sleeps for five minutes; run `down` when finished.

The network starts an additional 256 MiB, one-vCPU CoreDNS helper VM. `down` removes that helper with the network. See [service DNS behavior and limits](../../docs/SERVICE_DNS.md) and the [Compose verification matrix](../../docs/COMPOSE.md).
