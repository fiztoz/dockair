import os
from contextlib import closing
from pathlib import Path
import sys

import docker
from testcontainers.core.container import DockerContainer
from testcontainers.core.docker_client import get_docker_host

expected = os.environ["DOCKAIR_PROBE_EXPECT_SOCKET"]
configured = get_docker_host()
system_socket = "/var/run/docker.sock"
if sys.argv[1:] == ["--pristine"]:
    # Inspect the SDK's transport without contacting a daemon in this negative control.
    with closing(docker.from_env(version="1.45")) as client:
        transport = client.api.get_adapter("http+docker://localhost").socket_path
    if configured is not None or transport != system_socket or os.path.lexists(transport):
        raise RuntimeError(f"unexpected pristine Python endpoint {transport}")
    print(f"[python | pristine discovery] selected absent {transport} with the user alias installed", flush=True)
    sys.exit(0)

expected_config = None if expected == system_socket else f"unix://{expected}"
if configured != expected_config:
    raise RuntimeError("Testcontainers selected an unexpected Docker configuration")

marker = os.environ["DOCKAIR_PROBE_MARKER"]
guest = (DockerContainer("alpine:3.22")
         .with_kwargs(labels={"test.dockair.default-socket": marker})
         .with_env("PROOF", marker)
         .with_command(["sleep", "180"]))
client = guest.get_docker_client().client
transport = client.api.get_adapter("http+docker://localhost").socket_path
if Path(transport) != Path(expected):
    raise RuntimeError(f"unexpected Python workload transport {transport}")
print(f"DOCKAIR_SOCKET {transport}", flush=True)
with guest:
    result = guest.exec(["sh", "-c", 'printf %s "$PROOF"'])
    if result.exit_code != 0 or result.output != marker.encode():
        raise RuntimeError(f"unexpected exec result {result}")
    with open(os.environ["DOCKAIR_PROBE_RECEIPT"], encoding="ascii") as receipt:
        if receipt.read() != guest.get_container_id():
            raise RuntimeError("the private gateway observed a different container")
    print(f"DOCKAIR_PROOF {marker} {guest.get_container_id()}", flush=True)
