"""Exercise Compose's timed pull decisions against a private TLS registry on loopback."""
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import time


def verify(work, binary, sock, env, client, registry, name, marker, guest, archive, read_log, requests,
           cli, restart_gateway, stop_registry, safe, image_archive, seed_partial, gateway):
    def require(condition, message):
        if not condition:
            raise RuntimeError(message)

    project = "refresh-" + marker
    tag = "moving"
    ref = name + ":" + tag
    manifest_path = registry.path + "/manifests/" + tag
    model = work / "compose.json"
    container = project + "-worker-1"
    marker_b = marker + "-B"
    owned_digests = set()
    native_store = Path.home() / "Library/Application Support/com.apple.container/state.json"

    def native_refs():
        return {k: v["digest"] for k, v in json.loads(native_store.read_bytes()).items()}

    before = native_refs()
    require(ref not in before and gateway(sock, "GET", "/images/" + ref + "/json")[0] == 404,
            "generated test tag already exists locally")

    def compose(*args, success=True):
        command = ["docker", "compose"] if client == "docker" else [str(binary), "compose", "--socket", str(sock)]
        proc = subprocess.run([*command, "-p", project, "-f", str(model), *args], env=env, cwd=work,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
        output = (proc.stdout + proc.stderr).decode(errors="replace")
        require((proc.returncode == 0) == success, f"{client} compose {args}: " + safe(output))
        return output

    def policy(value):
        model.write_text(json.dumps({"services": {"worker": {"image": ref, "network_mode": "none",
                                                               "pull_policy": value}}}))

    def up(value, success=True):
        policy(value)
        return compose("up", "-d", "--wait", success=success)

    def timestamp():
        status, body = gateway(sock, "GET", "/images/" + ref + "/json")
        require(status == 200, "image inspect failed")
        value = json.loads(body).get("Metadata", {}).get("LastTagTime", "")
        require(value and not value.startswith("0001-"), f"{client}: missing Metadata.LastTagTime after pull")
        # Xcode's Python 3.9 accepts only three or six fractional digits.
        value = re.sub(r"\.(\d+)", lambda m: "." + m[1][:6].ljust(6, "0"), value)
        return datetime.fromisoformat(value.replace("Z", "+00:00"))

    def live(expected):
        row, = json.loads(cli("inspect", container))
        require(row["State"]["Running"] and row["Config"]["Labels"]["com.docker.compose.project" if client == "docker"
                else "com.dockair.compose.project"] == project, "unexpected service or owner")
        require(cli("exec", row["Id"], "/fixture", "print-proof") == expected, "guest read an unexpected /proof.txt")
        return row["Id"]

    def seed(source, value):
        _, index = seed_partial(registry, source, value)
        data, media, remote = registry.read_manifest("multi")
        require(index == remote, "seeded index digest mismatch")
        owned_digests.add(index)
        registry.write_manifest(tag, media, data)
        return media, data

    def registry_pull_after(offset):
        lines = read_log.read_bytes()[offset:].decode().splitlines()
        require(any(line in ("GET true " + manifest_path, "HEAD true " + manifest_path) for line in lines),
                "a successful pull made no authenticated request for the moving tag")

    def expired(after):
        # Docker Compose truncates some timestamps. Wait past the one-second policy deadline.
        remaining = (after - datetime.now(timezone.utc)).total_seconds() + 1.1
        require(remaining < 4, "gateway returned a pull timestamp in the future")
        time.sleep(max(0, remaining))

    def clean_images():
        references = native_refs()
        if ref in references:
            owned_digests.add(references[ref])
            cli("image", "rm", ref)
        for key, identity in native_refs().items():
            if key == "untagged@" + identity and identity in owned_digests and key not in before:
                subprocess.run(["container", "image", "rm", key], env=env, check=True, capture_output=True, timeout=30)
        require(native_refs() == before, "native image inventory differs after removing the fixture references")

    media_a, manifest_a = seed(archive, marker)
    second = work / "refresh-B.tar"
    image_archive(ref, marker_b, guest, second)
    try:
        offset = read_log.stat().st_size
        up("every_1h")
        registry_pull_after(offset)
        generation_a, first = live(marker), timestamp()
        owned_digests.add(native_refs()[ref])
        seed(second, marker_b)
        before_fresh = requests.stat().st_size
        up("daily")
        require(live(marker) == generation_a and timestamp() == first, "fresh daily replaced or pulled the service")
        restart_gateway()
        for policy in ("weekly", "every_1h"):
            up(policy)
            require(live(marker) == generation_a and timestamp() == first, f"fresh {policy} replaced or pulled the service")
        require(requests.stat().st_size == before_fresh, "fresh policy contacted the registry")
        print(f"PASS  {client} cold pull and daily/weekly/every cache reuse across a gateway restart", flush=True)

        expired(first)
        offset = read_log.stat().st_size
        up("every_1s")
        registry_pull_after(offset)
        generation_b, changed = live(marker_b), timestamp()
        require(generation_b != generation_a and changed > first, "expired refresh did not replace the service with B")
        owned_digests.add(native_refs()[ref])
        expired(changed)
        offset = read_log.stat().st_size
        up("every_1s")
        registry_pull_after(offset)
        refreshed = timestamp()
        require(live(marker_b) == generation_b and refreshed > changed, "same-digest pull did not renew in place")
        registry.write_manifest(tag, media_a, manifest_a)
        policy("weekly")
        offset = read_log.stat().st_size
        compose("pull", "worker")
        registry_pull_after(offset)
        explicit = timestamp()
        require(live(marker_b) == generation_b and explicit > refreshed, "explicit pull did not refresh in place")
        target, = json.loads(cli("image", "inspect", ref))
        require(target["Config"]["Labels"]["test.dockair.registry"] == marker, "explicit pull did not load revision A")
        stop_registry()
        expired(explicit)
        failure = up("every_1s", success=False).lower()
        require(any(word in failure for word in ("connect", "refused", "network", "unreachable", "pull")),
                "failed refresh returned an unrelated error: " + safe(failure))
        require(live(marker_b) == generation_b and timestamp() == explicit,
                "failed refresh replaced the guest or updated the pull timestamp")
        up("weekly")
        require(live(marker) not in (generation_a, generation_b) and timestamp() == explicit,
                "fresh up failed to deploy the explicitly pulled image while offline")
        print(json.dumps({"client": client, "remote_retag_replaced": True, "same_digest_kept_service": True,
                          "registry_failure_kept_service": True, "first_pull": first.isoformat(),
                          "changed_pull": changed.isoformat(), "same_digest_pull": refreshed.isoformat(),
                          "explicit_pull": explicit.isoformat(), "offline_up_used_explicit_pull": True}), flush=True)
    finally:
        try:
            if model.exists():
                compose("down", "--volumes", "--remove-orphans")
            require(not cli("ps", "-aq", "--filter", "name=" + container).strip(), "test service survived teardown")
        finally:
            clean_images()
