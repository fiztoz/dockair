"""Run official Dev Container templates through a private DockAir gateway the way upstream CI does.

Mirrors devcontainers/templates .github/workflows/test-pr.yaml: substitute option defaults, copy
test/<id> plus test-utils.sh into test-project, `devcontainer up --id-label`, stub extension folders,
then `devcontainer exec` the template's own test.sh. Afterwards it removes what that template created:
its containers, Compose networks and volumes, and images that appeared in Apple Container's store while
the template ran. Client tools get a scratch HOME so a host-side initializeCommand stays out of ~.

Usage, from the repository root with a devcontainers/templates checkout:
  python3 -I examples/devcontainers/run-templates.py --dockair .build/release/dockair \
      --templates ../templates --out results.jsonl alpine debian ...
  # Templates whose services share a network namespace, one pod gateway each:
  python3 -I examples/devcontainers/run-templates.py ... --pod-host bin/dockair-pod/host.py postgres ...
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

REPO = Path(__file__).resolve().parents[2]
CLI = REPO / "examples/devcontainers/node_modules/@devcontainers/cli/devcontainer.js"
sys.path.insert(0, str(REPO / "runtime/pod"))
from verification_gateway import serve  # noqa: E402

TEST_CMD = ('set -e && if [ -f "test-project/test.sh" ]; then cd test-project && if [ "$(id -u)" = "0" ]; '
            'then chmod +x test.sh; else sudo chmod +x test.sh; fi && ./test.sh; else ls -a; fi')


def sh(command, env, cwd=None, timeout=600, keep=6000):
    start = time.monotonic()
    try:
        result = subprocess.run(command, env=env, cwd=cwd, capture_output=True, timeout=timeout)
        code, out, err = result.returncode, result.stdout, result.stderr
    except subprocess.TimeoutExpired as expired:
        code, out, err = "timeout", expired.stdout or b"", expired.stderr or b""
    return {"code": code, "seconds": round(time.monotonic() - start, 1),
            "stdout": out.decode(errors="replace")[-keep:], "stderr": err.decode(errors="replace")[-keep:]}


def apple_images():
    listing = subprocess.run(["container", "image", "list", "--format", "json"], capture_output=True, timeout=120)
    return {image["configuration"]["name"] for image in json.loads(listing.stdout or b"[]")}


def free_gib():
    stat = os.statvfs("/System/Volumes/Data")
    return round(stat.f_bavail * stat.f_frsize / 2**30, 1)


def configure(template_dir):
    """Replace ${templateOption:X} with each option's default, as upstream CI does with sed."""
    meta = json.loads((template_dir / "devcontainer-template.json").read_text())
    for option, spec in (meta.get("options") or {}).items():
        value = spec.get("default")
        if value in ("", None):
            raise RuntimeError(f"option {option} has no default")
        key = "${templateOption:" + option + "}"
        for path in template_dir.rglob("*"):
            if path.is_file():
                try:
                    text = path.read_text()
                except UnicodeDecodeError:
                    continue
                if key in text:
                    path.write_text(text.replace(key, str(value)))


def extensions(template_dir):
    """Upstream reads a top-level `extensions` array after stripping // comments."""
    config = template_dir / ".devcontainer/devcontainer.json"
    if not config.is_file():
        config = template_dir / ".devcontainer.json"
    text = re.sub(r"//.*", " ", config.read_text())
    try:
        return [str(e) for e in (json.loads(re.sub(r",(\s*[}\]])", r"\1", text)).get("extensions") or [])]
    except ValueError:
        return []


def docker_lines(args, env):
    result = sh(["docker", *args], env, timeout=120, keep=10_000_000)
    return [line for line in result["stdout"].splitlines() if line.strip()]


def run_template(template_id, checkout, work, env, up_timeout, project=None):
    record = {"template": template_id, "free_gib_before": free_gib()}
    source = checkout / "src" / template_id
    target = work / template_id
    shutil.copytree(source, target, symlinks=True)
    configure(target)
    # The docker-existing-* templates extend a project's own Dockerfile or Compose file, so upstream CI
    # skips them. Give each the smallest project it expects and record that it was supplied.
    project_files = {
        "docker-existing-dockerfile": {".devcontainer/Dockerfile": "FROM mcr.microsoft.com/devcontainers/base:bookworm\n"},
        "docker-existing-docker-compose": {"docker-compose.yml": (
            "services:\n  your-service-name-here:\n    image: mcr.microsoft.com/devcontainers/base:bookworm\n")},
    }.get(template_id, {})
    for relative, text in project_files.items():
        (target / relative).write_text(text)
    if project_files:
        record["project_files"] = sorted(project_files)
    tests = checkout / "test" / template_id
    record["has_tests"] = tests.is_dir()
    if tests.is_dir():  # upstream CI does not test docker-existing-*; TEST_CMD then lists the folder
        project = target / "test-project"
        project.mkdir(exist_ok=True)
        for item in tests.iterdir():
            (shutil.copytree if item.is_dir() else shutil.copy2)(item, project / item.name)
        shutil.copy2(checkout / "test/test-utils/test-utils.sh", project / "test-utils.sh")

    images_before = apple_images()
    volumes_before = set(docker_lines(["volume", "ls", "-q"], env))
    label = f"test-container={template_id}"
    cli = ["node", str(CLI)]
    up = sh([*cli, "up", "--id-label", label, "--workspace-folder", str(target)], env, timeout=up_timeout)
    record["up"] = up
    if up["code"] == 0:
        names = " ".join(extensions(target))
        stub = ("mkdir -p $HOME/.vscode-server/bin $HOME/.vscode-server/extensions && cd $HOME/.vscode-server/extensions"
                f" && if [ \"{names}\" != '' ]; then echo \"{names}\" | xargs -n 1 mkdir -p; fi")
        record["stub"] = {k: v for k, v in sh([*cli, "exec", "--workspace-folder", str(target), "--id-label", label,
                                               "/bin/sh", "-c", stub], env, timeout=300).items() if k != "stdout"}
        test = sh([*cli, "exec", "--workspace-folder", str(target), "--id-label", label, "/bin/sh", "-c", TEST_CMD],
                  env, timeout=1800, keep=12000)
        record["test"] = test
        record["outcome"] = "pass" if test["code"] == 0 else "test-fail"
    else:
        record["outcome"] = "up-fail"

    # Evidence and cleanup: the dev container, then anything else in its Compose project.
    ids = docker_lines(["ps", "-aq", "--filter", f"label={label}"], env)
    projects = set()
    for container in ids:
        projects.update(docker_lines(["inspect", "--format",
                                      '{{index .Config.Labels "com.docker.compose.project"}}', container], env))
    # The CLI names the project <workspace folder>_devcontainer unless COMPOSE_PROJECT_NAME is set. Clean it
    # up even when Compose refused the dev container after creating its dependencies.
    projects.add(project or template_id + "_devcontainer")
    projects.discard("")
    members = set(ids)
    for name in projects:
        members.update(docker_lines(["ps", "-aq", "--filter", f"label=com.docker.compose.project={name}"], env))
    record["containers"] = []
    for container in sorted(members):
        for line in docker_lines(["ps", "-a", "--format", "{{json .}}", "--filter", f"id={container}"], env):
            row = json.loads(line)
            record["containers"].append({k: row.get(k) for k in ("Names", "Image", "State", "Status")})
    if record["outcome"] != "pass":
        record["logs"] = {c: sh(["docker", "logs", "--tail", "60", c], env, timeout=60, keep=4000)
                          for c in sorted(members)}
    cleanup = {}
    if members:
        cleanup["rm"] = sh(["docker", "rm", "-f", "-v", *sorted(members)], env, timeout=300)["code"]
    for name in projects:
        for network in docker_lines(["network", "ls", "-q", "--filter", f"label=com.docker.compose.project={name}"],
                                    env):
            cleanup.setdefault("networks", []).append(sh(["docker", "network", "rm", network], env)["code"])
    new_volumes = sorted(set(docker_lines(["volume", "ls", "-q"], env)) - volumes_before)
    if new_volumes:
        cleanup["volumes"] = new_volumes
        cleanup["volume_rm"] = sh(["docker", "volume", "rm", "-f", *new_volumes], env, timeout=300)["code"]
    new_images = sorted(apple_images() - images_before)
    if new_images:
        cleanup["images"] = new_images
        cleanup["image_rm"] = sh(["container", "image", "delete", *new_images], env, timeout=600)["code"]
    record["cleanup"] = cleanup
    record["free_gib_after"] = free_gib()
    return record


def gateway_env(base, binary_env):
    plugins = base / "client/cli-plugins"
    plugins.mkdir(parents=True)
    for plugin in ("docker-compose", "docker-buildx"):
        (plugins / plugin).symlink_to(Path(shutil.which(plugin)).resolve(strict=True))
    (base / "home").mkdir()
    keep = ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(base / "docker.sock"),
               DOCKAIR_HOME=str(base / "state"), DOCKAIR_SOCKET=str(base / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", PYTHONDONTWRITEBYTECODE="1", **binary_env)
    # Clients get a scratch HOME so host-side initializeCommand and ${env:HOME} mounts stay out of ~.
    return env, dict(env, HOME=str(base / "home"))


def record_one(out, template_id, checkout, work, client, up_timeout, extra=None):
    started = time.strftime("%H:%M:%S")
    try:
        record = run_template(template_id, checkout, work, client, up_timeout, client.get("COMPOSE_PROJECT_NAME"))
    except Exception as error:  # keep the sweep going; record the harness failure
        record = {"template": template_id, "outcome": "harness-error", "error": repr(error)}
    record.update(started=started, **(extra or {}))
    out.write(json.dumps(record) + "\n")
    out.flush()
    print(f"{started} {template_id}: {record['outcome']} (up {record.get('up', {}).get('seconds', 0)} s, "
          f"test {record.get('test', {}).get('seconds', 0)} s, {record.get('free_gib_after', '?')} GiB free)",
          flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dockair", type=Path, required=True)
    parser.add_argument("--templates", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--up-timeout", type=int, default=2700)
    parser.add_argument("--min-free-gib", type=float, default=20)
    parser.add_argument("--pod-host", type=Path, help="run each template on its own Compose pod gateway")
    parser.add_argument("ids", nargs="+")
    args = parser.parse_args()
    binary = args.dockair.resolve(strict=True)
    checkout = args.templates.resolve(strict=True)
    work = args.out.parent / (args.out.stem + "-work")
    work.mkdir(exist_ok=True)
    with args.out.open("a") as out:
        if args.pod_host is None:
            with tempfile.TemporaryDirectory(prefix="da-devc-", dir="/private/tmp") as root:
                base = Path(root)
                env, client = gateway_env(base, {})
                with serve(base, env, binary):
                    for template_id in args.ids:
                        if free_gib() < args.min_free_gib:
                            print(f"stopping: only {free_gib()} GiB free", flush=True)
                            break
                        record_one(out, template_id, checkout, work, client, args.up_timeout)
                shutil.copy(base / "gateway.log", args.out.with_suffix(".gateway.log"))
            return
        # The documented pod setup: one gateway per project, and the same name for Compose.
        host = str(args.pod_host.resolve(strict=True))
        for template_id in args.ids:
            if free_gib() < args.min_free_gib:
                print(f"stopping: only {free_gib()} GiB free", flush=True)
                break
            project = template_id + "-dc"
            with tempfile.TemporaryDirectory(prefix="da-devc-pod-", dir="/private/tmp") as root:
                base = Path(root)
                env, client = gateway_env(base, {"DOCKAIR_ENGINE_POD_PROJECT": project, "DOCKAIR_POD_HOST": host,
                                                 "COMPOSE_PROJECT_NAME": project})
                with serve(base, env, binary):
                    record_one(out, template_id, checkout, work, client, args.up_timeout, {"pod_project": project})
                shutil.copy(base / "gateway.log", args.out.with_suffix("." + template_id + ".gateway.log"))


if __name__ == "__main__":
    main()
