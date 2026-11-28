"""Verify stock Compose service selection against the installed gateway."""
import json

from verification_gateway import require


def verify_no_deps(work, project, run):
    project = project + "-selection"
    model = work / "stock-selection.yaml"
    model.write_text("""services:
  dependency:
    image: alpine:3.22
    pull_policy: never
    command: ["sleep", "600"]
  target:
    image: alpine:3.22
    pull_policy: never
    command: ["sleep", "600"]
    depends_on:
      - dependency
""")

    def compose(*args, **kwargs):
        return run("dockair", "compose", "-f", model, "-p", project, *args, **kwargs)

    def inventory():
        output = run("docker", "ps", "-aq", "--no-trunc", "--filter",
                     "label=com.dockair.compose.project=" + project).stdout.decode().splitlines()
        result = {}
        for cid in output:
            row, = json.loads(run("docker", "inspect", cid).stdout)
            labels = row["Config"]["Labels"]
            service = labels["com.dockair.compose.service"]
            require(labels["com.dockair.compose.project"] == project and service not in result and
                    row["State"]["Status"] == "running", "Unexpected stock Compose container")
            result[service] = row["Id"]
        return result

    try:
        compose("up", "-d", "--no-deps", "target", timeout=300)
        first = inventory()
        require(set(first) == {"target"}, "Unexpected cold --no-deps services: " + repr(sorted(first)))
        compose("up", "-d", timeout=300)
        second = inventory()
        require(set(second) == {"dependency", "target"} and second["target"] == first["target"],
                "Unqualified up did not add the dependency while preserving the target")
        return {"stock_no_deps_selection": True}
    finally:
        cleanup = compose("down", "--remove-orphans", "--volumes", check=False, timeout=240)
        require(cleanup.returncode == 0, "Stock selection project cleanup failed")
        for command in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q")):
            remaining = run("docker", *command, "--filter", "label=com.dockair.compose.project=" + project)
            require(not remaining.stdout.strip(), "Stock selection project retained " + command[0])
