"""Runs Testcontainers for Python 4.15 against the gateway selected by DOCKER_HOST, with Ryuk
enabled: wait strategies, exec, file copies, logs, exit codes, mounts, networks with aliases,
Dockerfile builds, and Ryuk's cleanup after a killed session. The PostgreSQL, MySQL, MongoDB,
Redis and Kafka modules are in test_modules.py, and direct Docker SDK calls in
test_docker_sdk.py. The native Swift test nativeTestcontainersPython starts a private gateway
and runs all three; see docs/TESTCONTAINERS.md.
"""

import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from uuid import uuid4

import docker
from testcontainers.core.container import DockerContainer
from testcontainers.core.image import DockerImage
from testcontainers.core.network import Network
from testcontainers.core.wait_strategies import (
    CompositeWaitStrategy,
    HttpWaitStrategy,
    LogMessageWaitStrategy,
    PortWaitStrategy,
)

NGINX = "nginx:1.27-alpine"
ALPINE = "alpine:3.22"

# A session that leaves a container and a network behind, then dies without any cleanup.
KILLED_SESSION = """
import os, signal
from testcontainers.core.container import DockerContainer
from testcontainers.core.labels import SESSION_ID
from testcontainers.core.network import Network

network = Network().create()
container = DockerContainer("alpine:3.22").with_network(network).with_command(["sleep", "300"]).start()
print(SESSION_ID, container.get_container_id(), network.id, flush=True)
os.kill(os.getpid(), signal.SIGKILL)
"""


def fetch(container: DockerContainer, path: str) -> str:
    url = f"http://{container.get_container_host_ip()}:{container.get_exposed_port(80)}{path}"
    with urllib.request.urlopen(url, timeout=5) as response:
        return response.read().decode()


def test_nginx_lifecycle(tmp_path: Path) -> None:
    serving = HttpWaitStrategy(80, "/proof.txt").for_response_predicate(lambda body: body == "pre-start-ok")
    nginx = (
        DockerContainer(NGINX)
        .with_exposed_ports(80)
        .with_env("PROOF", "env-ok")
        .with_kwargs(labels={"tc.proof": "label-ok"})
        .with_copy_into_container(b"pre-start-ok", "/usr/share/nginx/html/proof.txt")
        .waiting_for(CompositeWaitStrategy(PortWaitStrategy(80), serving, LogMessageWaitStrategy("start worker processes")))
    )
    with nginx:
        assert fetch(nginx, "/proof.txt") == "pre-start-ok"

        result = nginx.exec(["sh", "-c", "echo $PROOF; echo err >&2; exit 3"])
        assert result.exit_code == 3
        assert b"env-ok" in result.output and b"err" in result.output

        nginx.copy_into_container(b"post-start-ok", "/tmp/after.txt", 0o600)
        assert nginx.exec(["stat", "-c", "%a", "/tmp/after.txt"]).output.strip() == b"600"
        nginx.copy_from_container("/tmp/after.txt", tmp_path / "after.txt")
        assert (tmp_path / "after.txt").read_text() == "post-start-ok"

        tree = tmp_path / "tree"
        tree.mkdir()
        (tree / "a.txt").write_text("dir-ok")
        nginx.copy_into_container(tree, "/tmp")
        assert nginx.exec(["cat", "/tmp/tree/a.txt"]).output == b"dir-ok"

        stdout, stderr = nginx.get_logs()
        assert b"start worker processes" in stdout + stderr

        info = nginx.get_container_info()
        assert info is not None and info.Config.Labels["tc.proof"] == "label-ok"
        assert info.State.Running and info.NetworkSettings.Ports["80/tcp"]

        wrapped = nginx.get_wrapped_container()
        wrapped.stop(timeout=2)
        wrapped.start()
        serving.wait_until_ready(nginx)
        assert fetch(nginx, "/proof.txt") == "pre-start-ok"


def test_exit_code_and_streams() -> None:
    with DockerContainer(ALPINE).with_command(["sh", "-c", "echo out; echo err >&2; exit 7"]) as container:
        assert container.wait() == 7
        # Docker splits the two streams; DockAir reports Apple's single log as stdout.
        stdout, stderr = container.get_logs()
        assert sorted((stdout + stderr).splitlines()) == [b"err", b"out"]


def test_mounts(tmp_path: Path) -> None:
    (tmp_path / "in.txt").write_text("bind-ok")
    script = "cat /host/in.txt > /host/out.txt && grep -q ' /scratch tmpfs ' /proc/mounts && echo mounts-ok; sleep 30"
    container = (
        DockerContainer(ALPINE)
        .with_volume_mapping(tmp_path, "/host", "rw")
        .with_tmpfs_mount("/scratch")
        .with_command(["sh", "-c", script])
        .waiting_for(LogMessageWaitStrategy("mounts-ok").with_startup_timeout(30))
    )
    with container:
        assert (tmp_path / "out.txt").read_text() == "bind-ok"


def test_network_aliases() -> None:
    with Network() as network:
        server = (
            DockerContainer(NGINX)
            .with_network(network)
            .with_network_aliases("web-alias")
            .waiting_for(LogMessageWaitStrategy("start worker processes"))
        )
        client = (
            DockerContainer(ALPINE)
            .with_network(network)
            .with_command(["sh", "-c", "wget -qO- http://web-alias/ >/dev/null && echo alias-ok; sleep 30"])
            .waiting_for(LogMessageWaitStrategy("alias-ok").with_startup_timeout(30))
        )
        with server, client:
            pass


def test_dockerfile_build(tmp_path: Path) -> None:
    (tmp_path / "Dockerfile").write_text(
        'FROM alpine:3.22\nARG GREETING\nRUN echo "$GREETING" > /greeting\nCMD ["sh","-c","cat /greeting; sleep 30"]\n'
    )
    tag = f"dockair-tc-python:{uuid4().hex[:12]}"
    with DockerImage(path=tmp_path, tag=tag, buildargs={"GREETING": "built-ok"}) as image:
        with DockerContainer(str(image)).waiting_for(LogMessageWaitStrategy("built-ok").with_startup_timeout(30)):
            pass


def test_ryuk_reaps_a_killed_session() -> None:
    session = subprocess.run([sys.executable, "-c", KILLED_SESSION], capture_output=True, text=True, timeout=300)
    assert session.returncode == -signal.SIGKILL, session.stderr
    session_id, container_id, network_id = session.stdout.split()
    client = docker.from_env()
    try:
        # Ryuk reaps after its 10-second reconnection timeout, then exits and is removed itself.
        deadline = time.monotonic() + 90
        left = "nothing was checked"
        while time.monotonic() < deadline:
            # The low-level lists: the model's list inspects each entry, which races the removal.
            if client.api.containers(all=True, filters={"id": container_id}):
                left = "the session's container"
            elif client.api.networks(ids=[network_id]):
                left = "the session's network"
            elif client.api.containers(all=True, filters={"name": f"testcontainers-ryuk-{session_id}"}):
                left = "the Ryuk container"
            else:
                return
            time.sleep(1)
        raise AssertionError(f"{left} is still there")
    finally:
        client.close()
