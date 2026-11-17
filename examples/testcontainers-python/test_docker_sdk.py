"""The Docker SDK for Python 7.2 (docker-py), which Testcontainers for Python is built on and
hands out through get_docker_client() and get_wrapped_container(): how it tells a missing
image from other errors, a foreground run that removes its container, and its decoded pull,
event/stats streams, the guest process table exposed by top, and filesystem changes.
"""

import threading

import docker
import pytest

ALPINE = "alpine:3.22"


@pytest.fixture
def client():
    client = docker.from_env()
    yield client
    client.close()


def test_missing_image_raises_image_not_found(client: docker.DockerClient) -> None:
    # The SDK pulls on ImageNotFound, which it raises only for a 404 that says "No such image".
    with pytest.raises(docker.errors.ImageNotFound):
        client.images.get("dockair.invalid/missing:1")
    with pytest.raises(docker.errors.ImageNotFound):
        client.containers.create("dockair.invalid/missing:1")


def test_foreground_run_returns_only_the_output(client: docker.DockerClient) -> None:
    # The log is followed before the container is removed and read afterwards.
    assert client.containers.run(ALPINE, ["echo", "hello-run"], remove=True) == b"hello-run\n"
    with pytest.raises(docker.errors.ContainerError) as failure:
        client.containers.run(ALPINE, ["sh", "-c", "exit 4"], remove=True)
    assert failure.value.exit_status == 4


def test_decoded_pull_progress(client: docker.DockerClient) -> None:
    lines = list(client.api.pull("alpine", tag="3.22", stream=True, decode=True))
    assert lines[-1]["status"].startswith("Status: ")


def test_top_returns_guest_pids_without_the_inspection_process(client: docker.DockerClient) -> None:
    container = client.containers.run(
        ALPINE, ["sleep", "300"], detach=True, network_mode="none", mem_limit="256m", nano_cpus=1_000_000_000
    )
    try:
        for options in ({}, {"ps_args": "-o pid,ppid,user,args"}):
            table = container.top(**options)
            pid_column = table["Titles"].index("PID")
            assert len(table["Processes"]) == 1
            row = table["Processes"][0]
            assert len(row) == len(table["Titles"])
            assert row[pid_column] == "1"  # Guest namespace PID, not a macOS/host PID.
            assert row[-1] == "sleep 300"
        container.stop(timeout=0)
        with pytest.raises(docker.errors.APIError) as failure:
            container.top()
        assert failure.value.status_code == 409
    finally:
        container.remove(force=True)


def test_diff_compares_the_original_image_and_excludes_mounts(client: docker.DockerClient, tmp_path) -> None:
    container = client.containers.create(
        ALPINE, ["sleep", "300"], network_mode="none", mem_limit="256m", nano_cpus=1_000_000_000,
        volumes={str(tmp_path): {"bind": "/mounted-proof", "mode": "rw"}},
    )
    try:
        assert container.diff() == []  # A never-started filesystem, not an empty fallback.
        container.start()
        edited = container.exec_run(["sh", "-c", """
            set -eu
            mkdir -p /diff-sdk/sub
            printf 'added\\n' > /diff-sdk/added
            printf 'nested\\n' > /diff-sdk/sub/file
            ln /diff-sdk/added /diff-sdk/hardlink
            ln -s /etc /diff-sdk/link
            mkfifo /diff-sdk/fifo
            printf 'mounted\\n' > /mounted-proof/hidden
            printf 'changed\\n' >> /etc/issue
            rm /etc/alpine-release
        """])
        assert edited.exit_code == 0, edited.output
        expected = {
            "/diff-sdk": 1, "/diff-sdk/added": 1, "/diff-sdk/sub/file": 1,
            "/diff-sdk/hardlink": 1, "/diff-sdk/link": 1, "/diff-sdk/fifo": 1,
            "/etc/issue": 0, "/etc/alpine-release": 2,
        }
        for running in (True, False):
            if not running:
                container.stop(timeout=2)
            rows = container.diff()
            changes = {row["Path"]: row["Kind"] for row in rows}
            assert expected.items() <= changes.items()
            assert all(not path.startswith(("/mounted-proof", "/diff-sdk/link/")) for path in changes)
            assert len(changes) == len(rows)  # No duplicated paths or inspector artifacts.
        assert (tmp_path / "hidden").read_text() == "mounted\n"
    finally:
        container.remove(force=True)


def test_live_events_and_stats(client: docker.DockerClient) -> None:
    container = client.containers.create(ALPINE, ["sleep", "60"])
    try:
        events = client.events(decode=True, filters={"container": container.id})
        actions: list[str] = []
        reader = threading.Thread(target=lambda: actions.append(next(events)["Action"]), daemon=True)
        reader.start()
        container.start()
        reader.join(timeout=30)
        events.close()
        assert actions == ["start"]

        stats = container.stats(decode=True)
        sample = next(stats)
        stats.close()
        assert sample["id"] == container.id and "memory_stats" in sample
    finally:
        container.remove(force=True)
