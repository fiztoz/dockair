# Run the upstream lib/pq developer suite

The lib/pq v1.12.3 checkout includes a Compose service for PostgreSQL 18, SQL and TLS initialization, and Go tests. This verifier starts the project's unmodified `compose.yaml` through the signed DockAir CLI. It compiles the upstream tests for Linux ARM64 on the Mac. Go's `-exec` option runs each test binary inside the private PostgreSQL guest as the `postgres` user. The aliases required by upstream's TLS tests are installed in that guest. [Upstream development instructions](https://github.com/lib/pq/tree/v1.12.3#running-tests)

Use a Mac with stock Apple Container running, a built `bin/dockair`, Docker CLI, Docker Compose, Go 1.26 or newer, Python 3.9 or newer, and a free port at `127.0.0.1:5432`. The verifier checks the release archive digest and project tree. It uses plain PostgreSQL 18 from the public registry when the tag is missing locally.

```sh
archive="$(mktemp -t dockair-libpq)"
curl -qfsSL 'https://codeload.github.com/lib/pq/tar.gz/1f3e3d92865dd313b4e146968684d7e3836c76e8' -o "$archive"
python3 examples/upstream-libpq/verify.py "$archive"
```

The first test run uses the unmodified release. The verifier then edits a query in `TestSimpleQuery` in its disposable copy, checks that PostgreSQL returned 42 while the assertion expected 1, restores the original file, and runs that test again. It compares the final checkout digest and database boot ID with their original values. The runner saves the upstream Go JSON events, database image ID and before/after Docker inventories under the evidence directory it prints. It removes the project, its anonymous database disk and a newly pulled image tag, then stops its private gateway.
