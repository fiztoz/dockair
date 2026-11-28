"""Verify Compose label-file precedence, service selection and replacement on a stock gateway."""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, run, serve


def verify(work, binary, client):
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"))
    project = "labels-" + secrets.token_hex(5)
    token = secrets.token_hex(12)
    checkout = work / "checkout"
    checkout.mkdir()
    base = checkout / "defaults.labels"
    base.write_text("example.component=worker\nexample.team=base\nexample.owner=base\n")
    override = checkout / "release.labels"
    override.write_text("example.team=release\nexample.owner=release\nexample.revision=first\n")
    model = checkout / "compose.json"
    service = {"image": "alpine:3.22", "network_mode": "none", "pull_policy": "never",
               "command": ["sleep", "3600"], "stop_grace_period": "1s",
               "label_file": [base.name, override.name], "labels": {"example.owner": "inline"}}
    def save():
        model.write_text(json.dumps({"services": {"worker": service}}))
    save()
    cli = [binary if client == "dockair" else "docker", "compose", "-p", project, "-f", model]
    family = ("com.dockair" if client == "dockair" else "com.docker") + ".compose."
    name = project + "-worker-1"

    def docker(*args):
        return run(["docker", *args], env).stdout.decode().strip()

    def compose(*args):
        return run([*cli, *args], env).stdout.decode().strip()

    def check(name, revision, oneoff=False):
        row, = json.loads(docker("inspect", name))
        labels = row["Config"]["Labels"]
        require(row["State"]["Running"] and labels[family + "project"] == project, "Unexpected container identity")
        expected = {"example.component": "worker", "example.team": "release",
                    "example.owner": "inline", "example.revision": revision}
        require({k: labels.get(k) for k in expected} == expected, "Incorrect label precedence")
        if oneoff:
            require(labels["com.docker.compose.oneoff"].lower() == "true", "Missing one-off identity")
        return row["Id"]

    def selected(revision):
        return docker("ps", "-q", "--no-trunc", "--filter", "label=" + family + "project=" + project,
                      "--filter", "label=example.revision=" + revision).split()

    with serve(work, env, binary):
        require(docker("compose", "version", "--short").lstrip("v") == "5.8.0", "Expected Docker Compose 5.8.0")
        docker("image", "inspect", "alpine:3.22")
        oneoff = project + "-maintenance"
        try:
            compose("up", "-d")
            first = check(name, "first")
            require(selected("first") == [first], "Initial label selector missed the service")
            with override.open("a") as file:
                file.write("# comment-only change\n")
            compose("up", "-d")
            require(check(name, "first") == first, "Comment-only edit replaced the workload")
            override.write_text(override.read_text().replace("revision=first", "revision=" + token))
            compose("up", "-d")
            second = check(name, token)
            require(second != first and selected(token) == [second] and not selected("first"),
                    "A value edit did not move the label selector to a replacement")
            other = checkout / "renamed.labels"
            override.rename(other)
            try:
                compose("up", "-d")
            except RuntimeError as error:
                require(override.name in str(error), "Missing-file diagnostic did not identify the label file")
            else:
                raise RuntimeError("Compose accepted a missing label file")
            require(check(name, token) == second, "A missing label file disturbed the running service")
            service["label_file"][-1] = other.name
            save()
            compose("up", "-d")
            third = check(name, token)
            require(third != second and selected(token) == [third], "Changing the label file path did not replace the service")
            compose("run", "-d", "--no-deps", "--name", oneoff, "worker")
            job = check(oneoff, token, oneoff=True)
            require(set(selected(token)) == {third, job}, "Label selector missed the one-off")
        finally:
            # Teardown only needs the project identity, including when a label source is invalid.
            service.pop("label_file", None)
            save()
            jobs = docker("ps", "-aq", "--no-trunc", "--filter", "name=^/" + oneoff + "$",
                          "--filter", "label=com.docker.compose.project=" + project).split()
            if jobs:
                docker("rm", "-fv", *jobs)
            compose("down")
            require(not docker("ps", "-aq", "--filter", "label=" + family + "project=" + project),
                    "Project containers remain")
    return {"client": client, "generations": 3, "comment_reused": True, "missing_file_preserved_service": True,
            "inline_and_file_precedence": True, "oneoff_selected": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", required=True, choices=("docker", "dockair"))
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="da-labels-", dir="/private/tmp") as root:
        print(json.dumps(verify(Path(root), args.dockair.resolve(strict=True), args.client)))
