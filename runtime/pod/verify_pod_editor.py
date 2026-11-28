"""Verify a VS Code document save after attaching to a pod or reopening a local folder."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import shutil
import subprocess
import time
import uuid


EXTENSION_LOGS = "*/window*/exthost/ms-vscode-remote.remote-containers/remoteContainers-*.log"


def check_reopen_failure(data):
    for path in (data / "logs").glob(EXTENSION_LOGS):
        with path.open("rb") as source:
            source.seek(max(0, os.fstat(source.fileno()).st_size - 64 * 1024))
            tail = source.read().decode(errors="replace")
        if re.search(r"Command failed:[^\n]*devContainersSpecCLI\.js up ", tail):
            errors = re.findall(r"Error response from daemon: ([^\r\n]+)", tail)
            raise RuntimeError("The installed extension's workspace startup failed. " +
                               (errors[-1][:300] if errors else "See the private Dev Containers log."))



def check_probe_failure(entries, remote, remote_path, checkout, reopen):
    # Only a terminal failure from a probe activation for this workspace counts.
    runs = {e.get("run") for e in entries if e.get("event") == "activation" and
            ((e.get("scheme") == "vscode-remote" and e.get("remote") == remote
              and e.get("path") == remote_path) or
             (reopen and e.get("scheme") == "file" and not e.get("remote")
              and e.get("path") == str(checkout.resolve())))}
    failure = next((e for e in entries if e.get("event") == "failed" and e.get("run") in runs), None)
    if failure:
        raise RuntimeError("VS Code probe failed: " + str(failure.get("message", "unknown error")))


def probe_entries(events, offset):
    if not events.exists():
        return []
    with events.open("rb") as source:
        source.seek(offset)
        content = source.read().decode(errors="replace").splitlines(keepends=True)
    return [json.loads(line) for line in content if line.endswith("\n")]

def saved_python_receipt(checkout, probe, remote_path, row, expected_user="vscode"):
    filename = ".dockair-compose-editor-" + row["run"] + ".py"
    source = (checkout / filename).read_text()
    expected = (probe / "nonroot-task.py").read_text().replace("__DOCKAIR_CHALLENGE__", row["challenge"])
    receipt = json.loads((checkout / (filename + "." + str(row["round"]) + ".json")).read_bytes())
    if not (row["saved"] and not row["dirty"] and not row["closed"] and row["exitCode"] == 0
            and source == expected and receipt["challenge"] == row["challenge"]
            and receipt["platform"] == "linux" and receipt["user"] == expected_user and receipt["uid"] > 0
            and receipt["cwd"] == remote_path and receipt["source"] == remote_path + "/" + filename
            and receipt["sha256"] == hashlib.sha256(source.encode()).hexdigest()):
        raise RuntimeError("The open document and the non-root Linux task did not agree")
    return receipt


def saved_feature_task(checkout, probe, remote_path, row, token):
    filename = ".dockair-compose-editor-" + row["run"] + ".sh"
    expected = (probe / "feature-task.sh").read_text().replace("__DOCKAIR_CHALLENGE__", row["challenge"])
    output = (checkout / (filename + "." + str(row["round"]) + ".txt")).read_text().splitlines()
    if not (row["saved"] and not row["dirty"] and not row["closed"] and row["exitCode"] == 0
            and (checkout / filename).read_text() == expected and output == [
                row["challenge"], "1000", "vscode", "aarch64", remote_path, "producer", "intermediate",
                "consumer", token + "/intermediate/consumer"]):
        raise RuntimeError("The editor's saved task did not execute the installed Feature chain")
    return {"user": "vscode", "uid": 1000}


def saved_typescript_task(checkout, row, expected_user):
    filename = ".dockair-compose-editor-" + row["run"] + ".ts"
    source = 'const value: string = "' + row["challenge"] + '";\nconsole.log(value);\n'
    output = (checkout / (filename + "." + str(row["round"]) + ".txt")).read_text().splitlines()
    if not (row["saved"] and not row["dirty"] and not row["closed"] and row["exitCode"] == 0
            and (checkout / filename).read_text() == source and len(output) == 3
            and output[:2] == [row["challenge"], expected_user] and int(output[2]) > 0):
        raise RuntimeError("The editor's saved TypeScript did not compile and run as the remote user")
    return {"user": expected_user, "uid": int(output[2])}


def verify_editor(work, checkout, name, env, before_second_save=None, *, reopen=False, rebuild=None,
                  feature_token=None, installed_extensions=None, expected_user="vscode", typescript_task=False):
    bundle = Path("/Applications/Visual Studio Code.app/Contents")
    bundle_info = plistlib.loads((bundle / "Info.plist").read_bytes())
    code = bundle / "MacOS" / bundle_info["CFBundleExecutable"]
    examples = Path(__file__).resolve().parents[2] / "examples/devcontainers"
    installed = list((installed_extensions or Path.home() / ".vscode/extensions").glob(
        "ms-vscode-remote.remote-containers-*/package.json"))
    if not installed:
        raise RuntimeError("Install the VS Code Dev Containers extension before running the editor check")
    selected = max(installed, key=lambda p: tuple(int(n) for n in json.loads(p.read_bytes())["version"].split(".")[:3]))
    extensions = work / "code-extensions"
    extensions.mkdir()
    (extensions / selected.parent.name).symlink_to(selected.parent)
    wrapper = work / "docker-for-code"
    exports = ("DOCKER_HOST", "DOCKER_CONFIG", "COMPOSE_PROJECT_NAME", "BUILDX_BUILDER")
    wrapper.write_text("#!/bin/sh\nunset DOCKER_CONTEXT\n" +
                       "".join("export " + k + "=" + shlex.quote(env[k]) + "\n" for k in exports if k in env) +
                       "exec " + shlex.quote(shutil.which("docker")) + ' "$@"\n')
    wrapper.chmod(0o700)
    data = work / "code-data"
    (data / "User").mkdir(parents=True)
    settings = {
        "dev.containers.dockerPath": str(wrapper), "dev.containers.logLevel": "debug",
        "dev.containers.copyGitConfig": False, "dev.containers.gitCredentialHelperConfigLocation": "none",
        "dev.containers.dockerCredentialHelper": False, "dev.containers.githubCLILoginWithToken": False,
        "security.workspace.trust.enabled": False, "window.dialogStyle": "custom", "extensions.ignoreRecommendations": True,
        "telemetry.telemetryLevel": "off", "update.mode": "none", "workbench.startupEditor": "none"}
    if reopen:
        compose = work / "compose-for-code"
        compose.write_text("#!/bin/sh\nexec " + shlex.quote(str(wrapper)) + ' compose "$@"\n')
        compose.chmod(0o700)
        settings["dev.containers.dockerComposePath"] = str(compose)
    (data / "User/settings.json").write_text(json.dumps(settings))
    probe = work / "api-probe"
    shutil.copytree(examples / "api-probe", probe)
    (extensions / "dockair-local-test.dockair-api-probe-0.0.1").symlink_to(probe)
    if reopen:
        remote_path, remote = "/workspaces/" + checkout.name, "dev-container"
        target = [str(checkout)]
        probe_config = {"reopenFolder": str(checkout.resolve()), "path": remote_path, "editorUser": True}
    else:
        remote_path, remote = "/workspace", "attached-container"
        authority = "attached-container+" + json.dumps({"containerName": "/" + name}, separators=(",", ":")).encode().hex()
        target = ["--folder-uri", "vscode-remote://" + authority + remote_path]
        probe_config = {"authority": authority, "path": remote_path}
    if rebuild is not None:
        if not reopen:
            raise ValueError("Rebuild requires reopening a local folder")
        probe_config["rebuild"] = {"native": True}
    if feature_token is not None:
        probe_config["featureTask"] = True
    if typescript_task:
        probe_config["typescriptTask"] = True
    (probe / "compose.json").write_text(json.dumps(probe_config))
    # The isolated profile gets only editor and desktop variables, with no forwarded agent or registry credentials.
    allowed = ("PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "__CF_USER_TEXT_ENCODING")
    profile_env = {k: env[k] for k in allowed if k in env}
    if reopen and "COMPOSE_PROJECT_NAME" in env:
        profile_env["COMPOSE_PROJECT_NAME"] = env["COMPOSE_PROJECT_NAME"]
    if feature_token is not None:
        # This profile only receives the one-day loopback CA and the fixture's isolated Docker config.
        for key in ("DOCKER_CONFIG", "NODE_EXTRA_CA_CERTS", "NO_PROXY"):
            profile_env[key] = env[key]
    events = work / "api-probe.jsonl"
    # Ignore records from earlier launches if a disposable work directory is reused.
    offset = events.stat().st_size if events.exists() else 0
    with (work / "editor.log").open("ab") as log:
        automation = ["--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0"] if (
            os.environ.get("DOCKAIR_TEST_CODE_UI") == "1") else []
        process = subprocess.Popen([code, *automation, "--user-data-dir", data, "--extensions-dir", extensions,
                                    "--disable-background-timer-throttling", "--new-window", *target],
                                   stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=profile_env)
        try:
            challenge = secrets.token_hex(16)
            deadline = time.monotonic() + (1200 if rebuild is not None else 600 if reopen else 240)
            next_log_check = 0
            rebuild_first = None
            rebuild_challenge = str(uuid.uuid4())
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError("The private VS Code process exited before saving its remote document")
                if reopen and time.monotonic() >= next_log_check:
                    check_reopen_failure(data)
                    next_log_check = time.monotonic() + 2
                entries = probe_entries(events, offset)
                check_probe_failure(entries, remote, remote_path, checkout, reopen)
                if rebuild is not None:
                    for event in ("rebuild-before", "rebuild-command", "rebuild-after"):
                        if sum(e["event"] == event for e in entries) > 1:
                            raise RuntimeError("Duplicate " + event)
                    first = next((e for e in entries if e["event"] == "rebuild-before"), None)
                    if first and rebuild_first is None:
                        if not any(e["event"] == "activation" and e["run"] == first["run"]
                                   and e.get("remote") == remote and e.get("path") == remote_path for e in entries):
                            raise RuntimeError("Unexpected initial rebuild workspace")
                        commands = [e for e in entries if e["event"] == "reopen-issued"]
                        if len(commands) != 1 or commands[0]["command"] != "remote-containers.reopenInContainer":
                            raise RuntimeError("Expected exactly one Reopen command")
                        rebuild("before", first)
                        rebuild_first = first
                        staged = work / "rebuild-request.tmp"
                        staged.write_text(json.dumps({"run": first["run"], "challenge": rebuild_challenge}))
                        staged.replace(work / "rebuild-request.json")
                    after = next((e for e in entries if e["event"] == "rebuild-after"), None)
                    if after:
                        command = [e for e in entries if e["event"] == "rebuild-command"]
                        if (rebuild_first is None or len(command) != 1
                                or command[0]["command"] != "remote-containers.rebuildContainer"
                                or command[0]["run"] != rebuild_first["run"]
                                or command[0]["challenge"] != rebuild_challenge
                                or after["run"] == rebuild_first["run"]
                                or after["firstRun"] != rebuild_first["run"]
                                or after["challenge"] != rebuild_challenge
                                or not any(e["event"] == "activation" and e["run"] == after["run"]
                                           and e.get("remote") == remote and e.get("path") == remote_path for e in entries)):
                            raise RuntimeError("Rebuild command or replacement activation did not match")
                        rebuild("after", after)
                        return {"command": command[0]["command"], "reopen": commands[0]["command"],
                                "code": bundle_info["CFBundleShortVersionString"],
                                "extension": json.loads(selected.read_bytes())["version"],
                                "remote": remote, "remote_user": "vscode", "document_saves": 2}
                for row in entries:
                    if row["event"] != "compose-editor-saved":
                        continue
                    control = work / "compose-reconnected.json"
                    if row["round"] == 1 and control.exists():
                        continue
                    if not any(e["event"] == "activation" and e["run"] == row["run"]
                               and e.get("remote") == remote and e["scheme"] == "vscode-remote"
                               and e["path"] == remote_path for e in entries):
                        raise RuntimeError("Unexpected remote workspace or authority")
                    if reopen:
                        commands = [e for e in entries if e["event"] == "reopen-issued"]
                        if len(commands) != 1 or commands[0]["command"] != "remote-containers.reopenInContainer":
                            raise RuntimeError("The local window did not issue Reopen in Container exactly once")
                        receipt = (saved_typescript_task(checkout, row, expected_user) if typescript_task else
                                   saved_feature_task(checkout, probe, remote_path, row, feature_token)
                                   if feature_token is not None else saved_python_receipt(checkout, probe, remote_path, row, expected_user))
                    if row["round"] == 1 and not control.exists():
                        if before_second_save is not None:
                            before_second_save()
                        staged = control.with_suffix(".tmp")
                        staged.write_text(json.dumps({"run": row["run"], "challenge": challenge}))
                        staged.replace(control)
                    if row["round"] == 2:
                        if reopen:
                            if row["challenge"] != challenge:
                                raise RuntimeError("Second editor save did not answer the fresh challenge")
                            started = False
                            for path in (data / "logs").glob(EXTENSION_LOGS):
                                with path.open(errors="replace") as stream:
                                    started |= any("devContainersSpecCLI.js up " in line
                                                   and "--workspace-folder " + str(checkout) + " " in line for line in stream)
                            if not started:
                                raise RuntimeError("Missing the installed extension's startup for the local checkout")
                            return {"command": commands[0]["command"], "code": bundle_info["CFBundleShortVersionString"],
                                    "extension": json.loads(selected.read_bytes())["version"], "extension_up": True,
                                    "remote": remote, "remote_user": receipt["user"], "uid": receipt["uid"],
                                    "document_saves": 2}
                        file = checkout / (".dockair-compose-editor-" + row["run"] + ".txt")
                        if (row["saved"] and not row["dirty"] and not row["closed"] and row["challenge"] == challenge
                                and file.read_text() == "compose-editor:" + row["run"] + ":2:" + challenge + "\n"):
                            return
                        raise RuntimeError("The remote editor's saved document differs from the Mac workspace")
                time.sleep(0.4)
            raise RuntimeError("Timed out waiting for VS Code to save its remote document")
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=10)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="Reopen the transitive Feature fixture in an isolated VS Code profile.")
    parser.add_argument("work", type=Path)
    parser.add_argument("installed_extensions", type=Path)
    parser.add_argument("feature_token")
    args = parser.parse_args()
    print(json.dumps(verify_editor(args.work, args.work / "workspace", None, os.environ, reopen=True,
                                   installed_extensions=args.installed_extensions, feature_token=args.feature_token)))
