#!/usr/bin/env python3
"""Verify Docker login, push, and pull through DockAir against a disposable loopback registry."""
import argparse
import base64
import contextlib
import gzip
import hashlib
import hmac
import http.client
import io
import json
import os
from pathlib import Path
import runpy
import secrets
import shlex
import shutil
import socket
import ssl
import subprocess
import tarfile
import tempfile
import time
import urllib.parse
import urllib.request


FIXTURE = Path(__file__).resolve().parent / "tests/fixtures/registry-credentials"
LABEL = "test.dockair.registry"
OCI = "application/vnd.oci.image."


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def compact(value):
    return json.dumps(value, separators=(",", ":")).encode()


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def tar(files, executables=()):
    result = io.BytesIO()
    with tarfile.open(fileobj=result, mode="w") as archive:
        for path, data in files.items():
            entry = tarfile.TarInfo(path)
            entry.size = len(data)
            if path in executables:
                entry.mode = 0o755
            archive.addfile(entry, io.BytesIO(data))
    return result.getvalue()


def image_archive(reference, marker, guest, path):
    files = {"oci-layout": compact({"imageLayoutVersion": "1.0.0"})}

    def blob(media, data):
        key = digest(data)
        files["blobs/" + key.replace(":", "/")] = data
        return {"mediaType": OCI + media, "digest": key, "size": len(data)}

    layer = tar({"proof.txt": marker.encode(), "fixture": guest.read_bytes()}, executables=("fixture",))
    config = blob("config.v1+json", compact({
        "architecture": "arm64", "os": "linux", "config": {"Labels": {LABEL: marker}, "Cmd": ["/fixture"]},
        "rootfs": {"type": "layers", "diff_ids": [digest(layer)]},
    }))
    manifest = blob("manifest.v1+json", compact({
        "schemaVersion": 2, "mediaType": OCI + "manifest.v1+json", "config": config,
        "layers": [blob("layer.v1.tar+gzip", gzip.compress(layer, mtime=0))],
    }))
    manifest["platform"] = {"os": "linux", "architecture": "arm64"}
    manifest["annotations"] = {key: reference for key in (
        "org.opencontainers.image.ref.name", "io.containerd.image.name", "com.apple.containerization.image.name")}
    files["index.json"] = compact({"schemaVersion": 2, "manifests": [manifest]})
    path.write_bytes(tar(files))
    return digest(layer)


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


def gateway(socket_path, method, path, body=None, headers=None):
    connection = http.client.HTTPConnection("localhost", timeout=30)
    connection.sock = socket.socket(socket.AF_UNIX)
    connection.sock.settimeout(30)
    try:
        connection.sock.connect(str(socket_path))
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


class RegistryControl:
    """Independent OCI Distribution client for seeding and inspecting the loopback registry."""

    def __init__(self, host, cert, password, challenge, repo):
        self.base = "https://" + host
        self.path = "/v2/" + repo
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                urllib.request.HTTPSHandler(context=ssl.create_default_context(cafile=str(cert))))
        user = "fixture-control" if challenge == "tokens" else "fixture"
        self.auth = "Basic " + base64.b64encode((user + ":" + password).encode()).decode()
        if challenge == "bearer":
            query = urllib.parse.urlencode({"service": "dockair-fixture", "scope": "repository:" + repo + ":pull,push"})
            with self.request("GET", "/token?" + query) as response:
                self.auth = "Bearer " + json.load(response)["token"]

    def request(self, method, path, data=None, headers=None):
        request = urllib.request.Request(self.base + path, data=data, method=method,
                                         headers={"Authorization": self.auth, **(headers or {})})
        return self.opener.open(request, timeout=15)

    def read_manifest(self, tag):
        accept = OCI + "index.v1+json, " + OCI + "manifest.v1+json"
        with self.request("GET", self.path + "/manifests/" + tag, headers={"Accept": accept}) as response:
            data, media, remote = response.read(), response.headers["Content-Type"], response.headers["Docker-Content-Digest"]
        require(digest(data) == remote, "remote manifest digest mismatch")
        return data, media, remote

    def write_manifest(self, tag, media, data):
        with self.request("PUT", self.path + "/manifests/" + tag, data, {"Content-Type": media}) as response:
            require(response.status == 201, "registry refused manifest")

    def upload_blob(self, data):
        with self.request("POST", self.path + "/blobs/uploads/", b"") as response:
            upload = urllib.parse.urlparse(urllib.parse.urljoin(self.base, response.headers["Location"]))
        require("https://" + upload.netloc == self.base, "fixture returned a non-local upload")
        query = urllib.parse.parse_qsl(upload.query) + [("digest", digest(data))]
        with self.request("PUT", upload.path + "?" + urllib.parse.urlencode(query), data,
                          {"Content-Type": "application/octet-stream"}) as response:
            require(response.status == 201, "registry refused blob")


def seed_partial(registry, archive, marker):
    with tarfile.open(archive) as layout:
        def get(key):
            return layout.extractfile("blobs/" + key.replace(":", "/")).read()

        arm = json.load(layout.extractfile("index.json"))["manifests"][0]
        arm.pop("annotations")
        manifest = get(arm["digest"])
        decoded = json.loads(manifest)
        for child in [decoded["config"], *decoded["layers"]]:
            registry.upload_blob(get(child["digest"]))
        registry.write_manifest(arm["digest"], arm["mediaType"], manifest)

    # This unique amd64 scratch configuration exists exclusively on the registry.
    config = compact({"architecture": "amd64", "os": "linux", "config": {"Labels": {LABEL: marker + "-amd64"}},
                      "rootfs": {"type": "layers", "diff_ids": []}})
    def descriptor(media, data):
        return {"mediaType": OCI + media + ".v1+json", "digest": digest(data), "size": len(data)}
    registry.upload_blob(config)
    other = compact({"schemaVersion": 2, "mediaType": OCI + "manifest.v1+json",
                     "config": descriptor("config", config), "layers": []})
    amd = descriptor("manifest", other)
    amd["platform"] = {"os": "linux", "architecture": "amd64"}
    registry.write_manifest(amd["digest"], amd["mediaType"], other)
    index = compact({"schemaVersion": 2, "mediaType": OCI + "index.v1+json", "manifests": [arm, amd]})
    registry.write_manifest("multi", OCI + "index.v1+json", index)
    return arm, digest(index)


def verify_engine_tokens(work, sock, host, repo, archive, marker, cert, password, refresh, access, cli, cleanup, checked_output):
    registry = RegistryControl(host, cert, password, "tokens", repo)
    arm, root = seed_partial(registry, archive, marker)
    name = host + "/" + repo
    tags = ("multi", "arm", "both", "registry-only")
    def remove_images():
        for tag in reversed(tags):
            ref = name + ":" + tag
            if gateway(sock, "GET", "/images/" + ref + "/json")[0] == 200:
                cli("image", "rm", ref)
    cleanup.callback(remove_images)

    def login(field, value):
        code, body = gateway(sock, "POST", "/auth", compact({field: value, "serveraddress": host}),
                             {"Content-Type": "application/json"})
        checked_output(body)
        if code != 200 and value in (refresh, access) and not (work / "requests.bin.mode").exists():
            detail = json.loads(body).get("message", "")
            raise RuntimeError(f"{field} login returned HTTP {code}: {detail[:200]}")
        return code

    def transfer(path, field, value):
        auth = base64.urlsafe_b64encode(compact({field: value, "serveraddress": host})).decode()
        code, body = gateway(sock, "POST", path, headers={"X-Registry-Auth": auth})
        require(code == 200, "token transfer HTTP " + str(code))
        checked_output(body)
        records = [json.loads(line) for line in body.splitlines()]
        require(records and all(not row.get("error") for row in records), "registry token transfer returned an error")
        return records

    events = work / "requests.bin.tokens"
    mode = work / "requests.bin.mode"
    require(login("identitytoken", secrets.token_urlsafe(20)) >= 400, "invalid refresh credential was accepted")
    require(login("registrytoken", secrets.token_urlsafe(20)) >= 400, "invalid registry bearer was accepted")
    require(login("identitytoken", refresh) == 200, "refresh-token login failed")
    require(login("registrytoken", access) == 200, "registry bearer login failed")
    for behavior in ("other-origin", "redirect"):
        mode.write_text(behavior)
        require(login("identitytoken", refresh) >= 400, "unexpected refresh success for " + behavior)
    require("other-origin-request" not in events.read_text(), "refresh followed another authority")
    mode.unlink()

    cli("pull", "--platform=linux/arm64", name + ":multi")
    inspect = json.loads(cli("image", "inspect", name + ":multi"))[0]
    require(inspect["Id"] == root and inspect["Config"]["Labels"][LABEL] == marker,
            "selected-platform pull lost root index identity or config")
    cli("tag", name + ":multi", name + ":arm")
    messages = transfer("/images/" + name + "/push?tag=arm", "registrytoken", access)
    require("linux/arm64" in str(messages), "partial push did not report the published platform")
    arm_index, _, narrow = registry.read_manifest("arm")
    require(narrow != root and [m["digest"] for m in json.loads(arm_index)["manifests"]] == [arm["digest"]],
            "partial push lost the ARM image or published a missing AMD image")
    manifest, _, _ = registry.read_manifest(arm["digest"])
    with tarfile.open(archive) as layout:
        for layer in json.loads(manifest)["layers"]:
            with registry.request("GET", registry.path + "/blobs/" + layer["digest"]) as response:
                require(response.read() == layout.extractfile("blobs/" + layer["digest"].replace(":", "/")).read(),
                        "native push changed layer bytes")

    # A pre-issued credential is already usable at the registry. A challenge realm on
    # another port must receive no traffic, including when the requested tag is new locally.
    full, media, _ = registry.read_manifest("multi")
    registry.write_manifest("registry-only", media, full)
    before = events.read_text()
    mode.write_text("other-origin")
    pull_query = urllib.parse.urlencode({"fromImage": name, "tag": "registry-only", "platform": "linux/amd64"})
    transfer("/images/create?" + pull_query, "registrytoken", access)
    require(events.read_text() == before, "preissued bearer contacted the issuer or leaked a refresh token")
    mode.unlink()
    cli("tag", name + ":registry-only", name + ":both")
    cli("push", name + ":both")
    published, _, full_digest = registry.read_manifest("both")
    require(full_digest == root and published == full, "full index push changed the upstream digest or bytes")
    seen = events.read_text().splitlines()
    require("refresh repository:" + repo + ":pull" in seen and "refresh repository:" + repo + ":pull,push" in seen,
            "missing repository-scoped OAuth grants")
    require("refresh-at-registry" not in seen and "other-origin-request" not in seen,
            "credential reached an unintended endpoint")
    observed = (work / "oras-events").read_text().splitlines()
    require(any("fetch" in call for call in observed) and any("push" in call for call in observed),
            "ORAS did not transfer both inbound and outbound content")
    print("PASS  Docker helper refresh and Engine bearer transferred the exact two-platform index " + root
          + "; ARM-only push, origin isolation and credential pipes verified", flush=True)


def build_osxkeychain(work):
    require(os.uname().sysname == "Darwin", "the Keychain case requires macOS")
    env = dict(os.environ, GOPROXY="off", GOWORK="off", CGO_ENABLED="1")
    cache = Path(subprocess.check_output(["go", "env", "GOMODCACHE"], env=env, text=True).strip())
    version = "v0.9.3"
    module = cache / ("github.com/docker/docker-credential-helpers@" + version)
    require((module / "osxkeychain/cmd/main.go").is_file(),
            "cache github.com/docker/docker-credential-helpers@" + version + " before running the Keychain case")
    command = work / "keychain-command"
    command.mkdir()
    main = command / "main.go"
    guard = command / "no_ui.go"
    shutil.copyfile(module / "osxkeychain/cmd/main.go", main)
    shutil.copyfile(FIXTURE / "osxkeychain-no-ui.go.txt", guard)
    helper = work / "docker-credential-osxkeychain"
    subprocess.run(["go", "build", "-mod=readonly", "-o", str(helper), str(main), str(guard)],
                   cwd=module, env=env, check=True, timeout=180)
    return helper


def verify_osxkeychain(work, sock, host, repo, cert, password, wrong, archive, marker, helper, cli, cleanup):
    # The OS helper uses the user's default keychain. Docker may select it for this authority only.
    # Check metadata without requesting a password. Never overwrite a pre-existing record.
    authority = urllib.parse.urlsplit("https://" + host)
    require(authority.hostname == "127.0.0.1" and 0 < authority.port <= 65535, "expected the bound loopback registry")
    def item_present(owned=False):
        args = [str(helper), "probe-owned" if owned else "probe-port", str(authority.port)]
        result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.PIPE, text=True, timeout=5)
        require(result.returncode in (0, 44), "Keychain metadata query failed: " + result.stderr.strip())
        return result.returncode == 0

    require(not item_present(), "registry endpoint already has a Keychain entry")
    (work / "bin/docker-credential-osxkeychain").symlink_to(helper)
    config = work / "docker/config.json"
    config.write_bytes(compact({"credHelpers": {host: "osxkeychain"}}))
    def cleanup_keychain():
        if item_present(owned=True):
            subprocess.run([str(helper), "erase"], input=host.encode(), stdout=subprocess.DEVNULL, check=True, timeout=5)
        require(not item_present(), "synthetic registry Keychain entry still present")
    cleanup.callback(cleanup_keychain)
    registry = RegistryControl(host, cert, password, "basic", repo)
    arm, index = seed_partial(registry, archive, marker)
    repository = host + "/" + repo
    name = repository + ":multi"
    pinned_refs = [repository + "@" + pin for pin in (index, arm["digest"])]
    def cleanup_image(reference):
        route = "/images/" + reference + "/json"
        status, body = gateway(sock, "GET", route)
        if status == 404:
            return
        require(status == 200 and json.loads(body)["Config"]["Labels"].get(LABEL) == marker,
                "test image identity changed before cleanup")
        cli("image", "rm", reference)
        require(gateway(sock, "GET", route)[0] == 404, "test image reference remains")
    for reference in [name, *pinned_refs]:
        require(gateway(sock, "GET", "/images/" + reference + "/json")[0] == 404, "fixture image already exists")
        cleanup.callback(cleanup_image, reference)
    cli("login", host, "-u", "fixture", "--password-stdin", data=(wrong + "\n").encode(), success=False)
    require(not item_present(), "incorrect password created a Keychain record")
    cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())
    require(item_present(owned=True), "Docker login did not create its scoped Internet password")
    saved = json.loads(config.read_bytes())
    require(saved.get("credHelpers") == {host: "osxkeychain"} and
            all(not entry for entry in saved.get("auths", {}).values()), "Docker persisted credentials in its JSON config")
    events = work / "keychain-actions"
    before = events.read_text().splitlines()
    require("store" in before, "Docker login did not invoke the osxkeychain store action")
    cli("pull", "--platform=linux/arm64", name)
    require("get" in events.read_text().splitlines()[len(before):], "Docker pull did not query the osxkeychain helper")
    inspected = json.loads(cli("image", "inspect", name))[0]
    require(inspected["Id"] == index and inspected["Config"]["Labels"].get(LABEL) == marker,
            "authenticated pull returned an unexpected image")
    cleanup_image(name)
    verifier = Path(__file__).with_name("verify-private-pull.mjs").resolve().as_uri()
    probe = """
      import { readFileSync } from "node:fs";
      const { verifyInspection } = await import(process.argv[1]);
      const { output, target } = JSON.parse(readFileSync(0, "utf8"));
      await verifyInspection(output, target);
    """
    fields = "\n".join("{{json ." + key + "}}" for key in ("Id", "RepoDigests", "Os", "Architecture"))
    for pinned in pinned_refs:
        pin = pinned.split("@", 1)[1]
        before = len(events.read_text().splitlines())
        cli("pull", "--platform=linux/arm64", pinned)
        require("get" in events.read_text().splitlines()[before:], "pinned pull did not query the helper")
        output = cli("image", "inspect", "--format", fields, pinned)
        local = json.loads(output.splitlines()[0])
        require((local == pin) == (pin == index), "fixture did not exercise both native digest representations")
        target = {"provider": "loopback", "host": host, "repo": repo, "digest": pin, "image": pinned}
        subprocess.run(["node", "--input-type=module", "-e", probe, verifier],
                       input=compact({"output": output, "target": target}), check=True, timeout=45)
        print("PASS  Keychain pull matched registry digest " + pin + " with local image ID " + local, flush=True)
        cleanup_image(pinned)
    cli("logout", host)
    require("erase" in events.read_text().splitlines(), "Docker logout did not call the osxkeychain erase action")
    require(not item_present(), "Docker logout did not erase its Keychain entry")
    missing = subprocess.run([str(helper), "get"], input=host.encode(), capture_output=True, timeout=5)
    require(missing.returncode != 0 and b"credentials not found" in missing.stdout,
            "the upstream helper still returned a credential after logout")
    # The stock anonymous Apple pull uses the system trust store. Verify the registry's
    # logged-out response with this test's CA without installing it in that store.
    try:
        with registry.opener.open(registry.base + registry.path + "/manifests/multi", timeout=10):
            raise RuntimeError("anonymous registry request unexpectedly succeeded")
    except urllib.error.HTTPError as error:
        require(error.code == 401, "anonymous manifest HTTP status: " + str(error.code))
    print("PASS  Real macOS Internet password, stock Docker login/pull/logout, exact image " + index
          + ", incorrect login left no item, helper empty after logout, anonymous HTTPS returned 401", flush=True)


def verify_distribution(sock, env, host, repo, archive, marker, cert, password, challenge, sdk, cli, read_log, checked_output):
    control = RegistryControl(host, cert, password, challenge, repo)
    arm, root = seed_partial(control, archive, marker)
    name = host + "/" + repo
    index, media, remote = control.read_manifest("multi")
    require(root == remote, "registry did not retain seeded index")
    control.write_manifest("latest", media, index)
    # An OCI index may carry annotations whose bytes are not part of the Engine response.
    # This previously failed in the native registry client's default 4 MiB response buffer.
    large = compact(dict(json.loads(index), annotations={"org.dockair.fixture.padding": "x" * (4 << 20)}))
    require(4 << 20 < len(large) < 8 << 20, "large index fixture size is outside the regression window")
    control.write_manifest("large", media, large)
    child, child_media, child_digest = control.read_manifest(arm["digest"])
    path = "/v1.45/distribution/" + name + ":multi/json"
    status, body = gateway(sock, "GET", path)
    checked_output(body)
    require(status == 401, "anonymous distribution inspection of a private image must be denied")
    wrong_host = {"serveraddress": "localhost:" + host.split(":")[1], "username": "fixture", "password": password}
    auth = base64.urlsafe_b64encode(compact(wrong_host)).decode()
    before = read_log.stat().st_size
    status, body = gateway(sock, "GET", path, headers={"X-Registry-Auth": auth})
    checked_output(body)
    require(status == 400 and read_log.stat().st_size == before, "mismatched authority reached the registry")
    cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())
    start = read_log.stat().st_size
    # Use Docker's public SDK just like a consumer of Engine distribution-inspect.
    probe = """
import docker, json, sys
client = docker.from_env(version="1.45")
def inspect(ref):
    return client.images.get_registry_data(ref).attrs
print(json.dumps([inspect(ref) for ref in sys.argv[1:]]))
"""
    def inspect(*refs):
        result = subprocess.run([str(sdk), "-I", "-c", probe, *refs], env=env, capture_output=True, timeout=60)
        checked_output(result.stdout + result.stderr)
        require(result.returncode == 0, "Docker SDK distribution lookup failed: " + result.stderr.decode(errors="replace"))
        return json.loads(result.stdout)
    tagged, pinned, untagged, single = inspect(name + ":multi", name + "@" + root, name, name + "@" + child_digest)
    expected = {"Descriptor": {"digest": root, "size": len(index), "mediaType": media},
                "Platforms": [d["platform"] for d in json.loads(index)["manifests"]]}
    require(tagged == pinned == untagged == expected, "Docker SDK registry index descriptor/platforms differ")
    [large_result] = inspect(name + ":large")
    require(large_result == {"Descriptor": {"mediaType": media, "size": len(large), "digest": digest(large)},
                             "Platforms": expected["Platforms"]}, "large registry index digest/size/platforms differ")
    require(single == {"Descriptor": {"digest": child_digest, "size": len(child), "mediaType": child_media},
                       "Platforms": [arm["platform"]]}, "Docker SDK single manifest differs")
    # Change a tag at the registry. A local or memoized answer would return the old index.
    control.write_manifest("multi", child_media, child)
    require(inspect(name + ":multi", name + "@" + root) == [single, expected], "mutable tag or pinned digest changed incorrectly")
    reads = read_log.read_bytes()[start:].decode().splitlines()
    manifest = json.loads(child)
    require(any(line.endswith("/blobs/" + manifest["config"]["digest"]) for line in reads), "missing config fetch")
    for layer in manifest["layers"]:
        require(not any(line.endswith("/blobs/" + layer["digest"]) for line in reads), "inspection downloaded an image layer")
    require(gateway(sock, "GET", "/images/" + name + ":multi/json")[0] == 404, "inspection imported the remote image")
    token = base64.urlsafe_b64encode(compact(dict(wrong_host, serveraddress=host))).decode()
    status, body = gateway(sock, "GET", "/distribution/" + name + ":absent/json", headers={"X-Registry-Auth": token})
    checked_output(body)
    require(status == 404, "missing registry tag did not return Docker HTTP 404")
    print(f"PASS  Docker SDK inspected private multi-platform and single manifests, including a {len(large)}-byte index, "
          "followed a retag, preserved the digest pin, and fetched no layers", flush=True)


def verify_classic_build(work, sock, env, host, repo, marker, guest, cert, password, login, wrong, challenge, read_log,
                         cli, cleanup):
    """Private bases for `docker build` without BuildKit. Only Docker's X-Registry-Config carries the login."""
    user, secret = login
    registry = RegistryControl(host, cert, password, challenge, repo)
    name = host + "/" + repo
    output = "dockair-classic-" + marker + ":"
    context = work / "context"
    context.mkdir()
    (context / "local").write_text("local " + marker)
    env["DOCKER_BUILDKIT"] = "0"

    def upload(media, data):
        registry.upload_blob(data)
        return {"mediaType": OCI + media, "digest": digest(data), "size": len(data)}

    def publish(tag, media, manifest):
        data = compact({"schemaVersion": 2, "mediaType": OCI + media, **manifest})
        registry.write_manifest(tag or digest(data), OCI + media, data)
        return {"mediaType": OCI + media, "digest": digest(data), "size": len(data)}

    def seed(tag, text, architecture="arm64"):
        """An image that exists only on the registry, with its text in /proof.txt."""
        layer = tar({"proof.txt": text.encode(), "fixture": guest.read_bytes()}, executables=("fixture",))
        platform = {"os": "linux", "architecture": architecture}
        if architecture == "arm":
            platform["variant"] = "v7"
        config = compact({**platform, "config": {}, "rootfs": {"type": "layers", "diff_ids": [digest(layer)]}})
        entry = publish(tag, "manifest.v1+json", {
            "config": upload("config.v1+json", config),
            "layers": [upload("layer.v1.tar+gzip", gzip.compress(layer, mtime=0))]})
        return dict(entry, platform=platform)

    def save(server, user, secret):
        subprocess.run([str(FIXTURE / "docker-credential-dockair-fixture"), "store"], env=env, check=True, timeout=5,
                       input=compact({"ServerURL": server, "Username": user, "Secret": secret}))

    def build(tag, dockerfile, *options, success=True):
        (context / "Dockerfile").write_text(dockerfile)
        return cli("build", "-t", output + tag, *options, str(context), success=success)

    def files(tag):
        saved = subprocess.run(["docker", "save", output + tag], env=env, capture_output=True, check=True, timeout=60)
        found = {}
        with tarfile.open(fileobj=io.BytesIO(saved.stdout)) as archive:
            def read(entry):
                return archive.extractfile("blobs/" + entry["digest"].replace(":", "/")).read()

            manifest = json.load(archive.extractfile("index.json"))
            while "manifests" in manifest:
                manifest = json.loads(read(next(
                    entry for entry in manifest["manifests"]
                    if entry.get("platform", {}).get("architecture", "arm64") == "arm64")))
            for layer in manifest["layers"]:
                with tarfile.open(fileobj=io.BytesIO(read(layer))) as content:
                    found.update({entry.name: content.extractfile(entry).read().decode()
                                  for entry in content if entry.isfile() and entry.name != "fixture"})
        return found

    def reads():
        return read_log.read_text().splitlines() if read_log.exists() else []

    first = seed("base", "first " + marker)
    seed("tools", "tools " + marker)
    # No container here can run the last two, but a build can copy files from them.
    platforms = [seed(None, arch + " " + marker, arch) for arch in ("arm64", "amd64", "386", "arm")]
    publish("multi", "index.v1+json", {"manifests": platforms})
    base, tools, multi, staged, direct = [name + ":" + tag for tag in ("base", "tools", "multi", "staged", "direct")]
    pinned = name + "@" + first["digest"]
    outputs = [output + tag for tag in ("unrelated", "stages", "pinned", "mounted", "stored", "refreshed")]

    def remove_images():
        for reference in [*outputs, base, tools, multi, staged, direct, pinned]:
            if gateway(sock, "GET", "/images/" + reference + "/json")[0] == 200:
                cli("image", "rm", reference)
    cleanup.callback(remove_images)

    # Docker sends every saved login with every build. None of these two belongs to an image here.
    save("other.invalid", "fixture", wrong)
    save("token.invalid", "<token>", wrong)
    build("unrelated", "FROM scratch\nCOPY local /local\n")
    require(files("unrelated") == {"local": "local " + marker}, "unexpected files in the build without a private base")
    save(host, user, wrong)
    message = build("stages", f"FROM {base}\n", success=False)
    require("could not pull " + base + " with the client's registry login" in message and "401" in message,
            "unexpected refusal of a wrong password: " + message[-1000:])
    require(gateway(sock, "GET", "/images/" + base + "/json")[0] == 404, "a refused build stored the private base")
    print("PASS  Classic build ignored logins for other registries and reported a wrong password", flush=True)

    save(host, user, secret)
    build("stages", f"""ARG BASE
FROM --platform=amd64 {multi} AS other
FROM --platform=linux/386 {multi} AS x86
FROM --platform=linux/arm/v7 {multi} AS arm
FROM ${{BASE}}
COPY --from={tools} /proof.txt /tools
COPY --from=other /proof.txt /amd64
COPY --from=x86 /proof.txt /386
COPY --from=arm /proof.txt /arm
COPY --from={multi} /proof.txt /arm64
COPY local /local
""", "--build-arg", "BASE=" + base)
    expected = {key: key + " " + marker for key in ("tools", "amd64", "386", "arm", "arm64", "local")}
    require(files("stages") == dict(expected, **{"proof.txt": "first " + marker}), "wrong files from the private images")
    for tag in ("base", "tools", "multi"):
        require(f"HEAD true {registry.path}/manifests/{tag}" in reads(), "no authenticated request for " + tag)
    build("pinned", f"FROM {pinned}\n")
    require(files("pinned") == {"proof.txt": "first " + marker}, "wrong files from the pinned base")
    print("PASS  Classic build used private bases by build argument and digest, a COPY --from image and other platforms",
          flush=True)

    # The builder must not know the mounted images yet: it would use its cache.
    for tag in ("staged", "direct"):
        seed(tag, tag + " " + marker)
    run = 'RUN --mount=type=bind,from=%s,target=/tools ["/fixture", "print-proof"]\n'
    build("mounted", f"FROM {staged} AS tools\nFROM {base}\n" + run % "tools")
    cli("pull", direct)
    require("failed to do request" in build("mounted", f"FROM {base}\n" + run % direct, success=False),
            "BuildKit did not fetch a directly mounted image by itself; update the limit in docs/COMPATIBILITY.md")
    print("PASS  Classic build mounted a private image through a stage", flush=True)

    seed("base", "second " + marker)
    before = len(reads())
    # A stored image needs no login, so a token that DockAir cannot use does not matter.
    save(host, "<token>", wrong)
    build("stored", f"FROM {base}\n")
    require(files("stored") == {"proof.txt": "first " + marker} and len(reads()) == before,
            "a stored base was not used, or the build asked the registry for it")
    save(host, user, secret)
    build("refreshed", f"FROM {base}\n", "--pull")
    require(files("refreshed") == {"proof.txt": "second " + marker}, "--pull did not fetch the moved tag")
    # The builder still has the layers of the old image. It must want the new ones, which it cannot fetch.
    seed("staged", "moved " + marker)
    before = len(reads())
    message = build("mounted", f"FROM {base}\n" + run % staged, "--pull", success=False)
    require("failed to do request" in message and f"HEAD true {registry.path}/manifests/staged" in reads()[before:],
            "--pull did not refresh a mounted image: " + message[-1000:])
    remove_images()
    print("PASS  Classic build used a stored private base, and --pull fetched the moved tag with the login", flush=True)


def verify(work, binary, registry_bin, guest, challenge, oras=None, keychain_helper=None, distribution_sdk=None,
           compose_refresh=None, classic_build=False):
    marker = secrets.token_hex(10)
    # Docker CLI 29.10.0's device manager supplies the generated AutoPAT in AuthConfig.Password.
    password = "dckr_pat_" + secrets.token_urlsafe(32)
    wrong = secrets.token_urlsafe(32)
    legacy = secrets.token_urlsafe(32)
    preissued = secrets.token_urlsafe(32)
    repo = "dockair/fixture-" + marker
    protected = [password, wrong, legacy, preissued]
    if challenge == "tokens":
        for scope in ("", "repository:" + repo + ":pull", "repository:" + repo + ":pull,push"):
            protected.append(hmac.digest(password.encode(), ("access:" + scope).encode(), "sha256").hex())
    config = work / "docker"
    config.mkdir()
    compose_plugin = shutil.which("docker-compose")
    if compose_plugin:
        plugins = config / "cli-plugins"
        plugins.mkdir()
        (plugins / "docker-compose").symlink_to(compose_plugin)
    (config / "config.json").write_text(json.dumps({"credsStore": "dockair-fixture"}))
    creds = work / "credentials.json"
    # Refuse to invoke Docker if a subprocess dropped the fixture config and would use the user's default.
    commands = work / "bin"
    commands.mkdir()
    shim = commands / "docker"
    shim.write_text("#!/bin/sh\n" + 'test "$DOCKER_CONFIG" = ' + shlex.quote(str(config))
                    + " || { echo 'Docker config missing from subprocess' >&2; exit 124; }\n"
                    + "exec " + shlex.quote(shutil.which("docker")) + ' "$@"\n')
    shim.chmod(0o700)
    sock = work / "api.sock"
    cert = work / "tls.crt"
    key = work / "tls.key"
    openssl_config = work / "tls.cnf"
    openssl_config.write_text(
        "[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n"
        "[ext]\nsubjectAltName=IP:127.0.0.1,DNS:localhost\nbasicConstraints=critical,CA:TRUE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\nextendedKeyUsage=serverAuth\n")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-config", str(openssl_config), "-keyout", str(key), "-out", str(cert)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    env = {key: os.environ[key] for key in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "DEVELOPER_DIR")
           if key in os.environ}
    env.update(DOCKER_HOST="unix://" + str(sock), DOCKER_CONFIG=str(config), SSL_CERT_FILE=str(cert),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", DOCKAIR_FIXTURE_CREDENTIALS=str(creds),
               PATH=os.pathsep.join((str(commands), str(FIXTURE), env["PATH"])), NO_PROXY="127.0.0.1,localhost")

    def safe(output):
        for secret in protected:
            output = output.replace(secret, "[redacted]")
        return output

    def checked_output(payload):
        require(all(value.encode() not in payload for value in protected), "fixture credential appeared in output")

    def cli(*args, data=None, success=True):
        result = subprocess.run(["docker", *args], input=data, capture_output=True, env=env, timeout=90)
        output = (result.stdout + result.stderr).decode(errors="replace")
        require((result.returncode == 0) == success, "docker " + args[0] + ": " + safe(output))
        checked_output(result.stdout + result.stderr)
        return result.stdout.decode(errors="replace") if success else output

    with contextlib.ExitStack() as cleanup:
        requests = work / "requests.bin"
        read_log = work / "registry-reads"
        registry = subprocess.Popen([str(registry_bin), str(cert), str(key), "basic" if keychain_helper else challenge],
                                    env=dict(env, DOCKAIR_FIXTURE_PASSWORD=password, DOCKAIR_FIXTURE_REPOSITORY=repo,
                                             DOCKAIR_FIXTURE_READ_LOG=str(read_log)
                                             if distribution_sdk or compose_refresh or classic_build else "",
                                             DOCKAIR_FIXTURE_REQUESTS=str(requests),
                                             DOCKAIR_FIXTURE_REFRESH=legacy, DOCKAIR_FIXTURE_ACCESS=preissued),
                                    stdout=subprocess.PIPE, text=True)
        cleanup.callback(stop, registry)
        host = registry.stdout.readline().strip()
        require(host.startswith("127.0.0.1:"), "registry did not bind to loopback")
        if challenge == "tokens":
            observer = work / "observed-oras"
            observer.write_text("#!/bin/sh\nexec " + " ".join(shlex.quote(str(x)) for x in (
                shutil.which("python3"), FIXTURE / "observe-oras.py", oras, host, work / "oras-events"
            )) + ' "$@"\n')
            observer.chmod(0o700)
            env["DOCKAIR_ORAS"] = str(observer)
        daemon_log = cleanup.enter_context((work / "gateway.log").open("w"))
        cleanup.callback(lambda: checked_output((work / "gateway.log").read_bytes()))
        def start_gateway():
            process = subprocess.Popen([str(binary), "serve", "--data-dir", str(work / "state"), "--socket", str(sock)],
                                       stdout=daemon_log, stderr=subprocess.STDOUT, env=env)
            for _ in range(150):
                if process.poll() is not None:
                    raise RuntimeError("gateway did not start: " + safe((work / "gateway.log").read_text()))
                try:
                    if gateway(sock, "GET", "/_ping") == (200, b"OK"):
                        return process
                except OSError:
                    pass
                time.sleep(0.1)
            stop(process)
            raise RuntimeError("private gateway did not respond")

        daemon = start_gateway()
        cleanup.callback(lambda: stop(daemon))
        def restart_gateway():
            nonlocal daemon
            old = daemon
            stop(old)
            try:
                gateway(sock, "GET", "/_ping")
            except OSError:
                pass
            else:
                raise RuntimeError("gateway socket still answered after shutdown")
            daemon = start_gateway()
            require(daemon.pid != old.pid, "gateway did not change process")

        name = host + "/" + repo
        published = name + ":published"
        restored = name + ":restored"
        compose_ref = name + ":compose"
        partial_name = name + "-partial"
        archive = work / "fixture.tar"
        layer = image_archive(published, marker, guest, archive)
        if compose_refresh:
            control = RegistryControl(host, cert, password, challenge, repo)
            cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())
            fixture = runpy.run_path(str(FIXTURE / "compose_refresh.py"))
            fixture["verify"](work, binary, sock, env, compose_refresh, control, name, marker, guest, archive,
                              read_log, requests, cli, restart_gateway, lambda: stop(registry), safe,
                              image_archive, seed_partial, gateway)
            return
        if distribution_sdk:
            verify_distribution(sock, env, host, repo, archive, marker, cert, password, challenge,
                                distribution_sdk, cli, read_log, checked_output)
            return
        if classic_build:
            login = ("<token>", legacy) if challenge == "tokens" else ("fixture", password)
            verify_classic_build(work, sock, env, host, repo, marker, guest, cert, password, login, wrong, challenge,
                                 read_log, cli, cleanup)
            return
        if keychain_helper:
            env["DOCKAIR_KEYCHAIN_FIXTURE_TRACE"] = str(work / "keychain-actions")
            verify_osxkeychain(work, sock, host, repo, cert, password, wrong, archive, marker, keychain_helper, cli, cleanup)
            return
        if challenge == "tokens":
            # Only the Docker client/helper sees this environment. The already-started gateway
            # must receive the credential from Docker's X-Registry-Auth request.
            env.update(DOCKAIR_FIXTURE_TOKEN_SERVER=host, DOCKAIR_FIXTURE_HELPER_TOKEN=legacy)
            verify_engine_tokens(work, sock, host, repo, archive, marker, cert, password, legacy, preissued, cli, cleanup, checked_output)
            return
        # docker-java 3.7.1 also sends every field that has no value, as null.
        unset = dict.fromkeys(["email", "auth", "registrytoken", "identitytoken", "stackOrchestrator"])
        login = lambda secret: {"username": "fixture", "password": secret, "serveraddress": host, **unset}
        status, msg = gateway(sock, "POST", "/auth", compact(login(wrong)), {"Content-Type": "application/json"})
        require(status == 401 and b"credential" in msg, "gateway wrong-password response: " + str(status) + " " + safe(msg.decode()))
        cli("login", host, "-u", "fixture", "--password-stdin", data=(wrong + "\n").encode(), success=False)
        require(not creds.exists() or not json.loads(creds.read_text()), "failed login persisted credentials")

        # Docker's native-store adapter maps this special helper username to Engine IdentityToken.
        helper = str(FIXTURE / "docker-credential-dockair-fixture")
        subprocess.run([helper, "store"], input=compact({"ServerURL": host, "Username": "<token>", "Secret": legacy}),
                       env=env, check=True, timeout=5)
        count = requests.stat().st_size
        message = cli("pull", name + ":legacy-helper", success=False)
        require("IdentityToken" in message and "refresh-token exchange" in message, "incorrect helper refusal: " + safe(message))
        for field, detail in [("identitytoken", b"refresh-token exchange"), ("registrytoken", b"pre-issued bearer token")]:
            status, msg = gateway(sock, "POST", "/auth", compact({field: legacy, "serveraddress": host}),
                                  {"Content-Type": "application/json"})
            require(status == 501 and detail in msg and legacy.encode() not in msg, "unexpected token login response")
        require(requests.stat().st_size == count, "unsupported token credentials reached the registry")
        subprocess.run([helper, "erase"], input=host.encode(), env=env, check=True, timeout=5)
        print("PASS  Docker <token> helper and Engine token fields received specific refusals without registry traffic", flush=True)

        # Replay the engine request shape produced after the client-side Hub device grant.
        status, msg = gateway(sock, "POST", "/auth", compact(login(password)), {"Content-Type": "application/json"})
        require(status == 200 and json.loads(msg)["Status"] == "Login Succeeded", "AutoPAT-shaped login failed")
        cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())
        require(any(entry["Secret"] == password for entry in json.loads(creds.read_text()).values()),
                "Docker did not use the isolated credential helper")
        print("PASS  Docker login rejected a wrong password and stored the synthetic AutoPAT in the fixture helper", flush=True)

        def cleanup_images():
            for ref in (partial_name + ":narrowed", partial_name + ":multi", compose_ref, restored, published):
                status, _ = gateway(sock, "GET", "/images/" + ref + "/json")
                if status == 200:
                    cli("image", "rm", ref)

        cleanup.callback(cleanup_images)
        cli("load", "-i", str(archive))
        def transfer_error(path, credentials, expected_http):
            auth = base64.urlsafe_b64encode(compact(credentials)).decode()
            code, response = gateway(sock, "POST", path, headers={"X-Registry-Auth": auth})
            require(code == expected_http, f"unexpected transfer HTTP {code}: " + safe(response.decode()))
            records = [json.loads(line) for line in response.splitlines()]
            if code == 200:
                error = records[-1]
                require(error.get("error") and error["error"] == error.get("errorDetail", {}).get("message"),
                        "missing Docker streaming transfer error: " + safe(response.decode()))
                require("401" in error["error"], "transfer did not report rejected credentials: " + safe(response.decode()))
            else:
                require(records[-1].get("message"), "missing Docker API error")
            require(password.encode() not in response and wrong.encode() not in response, "transfer exposed a credential")

        push = "/images/" + name + "/push?tag=published"
        pull = "/images/create?" + urllib.parse.urlencode({"fromImage": name, "tag": "restored", "platform": "linux/arm64"})
        transfer_error(push, login(wrong), 200)
        transfer_error(pull, login(wrong), 200)
        transfer_error(push, dict(login(password), serveraddress="localhost:" + host.split(":")[1]), 400)
        print("PASS  Gateway returned Docker transfer errors for wrong credentials and rejected registry mismatch", flush=True)
        cli("push", published)

        # Make an alternate tag solely on the registry so a successful pull has to create a new local reference.
        control = RegistryControl(host, cert, password, challenge, repo)
        body, media, remote_digest = control.read_manifest("published")
        for tag in ["restored", "compose"]:
            control.write_manifest(tag, media, body)
        require(gateway(sock, "GET", "/images/" + restored + "/json")[0] == 404, "restore tag already exists locally")
        cli("pull", "--platform=linux/arm64", restored)
        record = json.loads(cli("image", "inspect", restored))[0]
        require(record["Config"]["Labels"].get(LABEL) == marker, "image config did not survive transfer")
        require(record["RootFS"]["Layers"] == [layer], "image layer did not survive transfer")
        print("PASS  Docker push and pull round-tripped the image config and layer, manifest " + remote_digest, flush=True)

        project = "dockair-reg-" + marker
        compose_file = work / "compose.json"
        service = {"image": compose_ref, "network_mode": "none", "pull_policy": "never"}
        def write_project():
            if service.get("pull_policy") == "never":
                # Both a project network and named volume would be created if preflight ran too late.
                offline = {"image": compose_ref, "pull_policy": "never", "volumes": ["data:/data"]}
                project_config = {"services": {"fixture": offline}, "volumes": {"data": {}}}
            else:
                project_config = {"services": {"fixture": service}}
            compose_file.write_bytes(compact(project_config))

        def compose(*arguments, success=True):
            result = subprocess.run([str(binary), "compose", "--socket", str(sock), "-p", project, "-f", str(compose_file),
                                     *arguments], capture_output=True, env=env, timeout=180)
            output = (result.stdout + result.stderr).decode(errors="replace")
            if (result.returncode == 0) != success:
                image_status, _ = gateway(sock, "GET", "/images/" + compose_ref + "/json")
                raise RuntimeError(f"dockair compose (local image HTTP {image_status}): " + safe(output))
            return output

        def empty_project():
            label = "label=com.dockair.compose.project=" + project
            for args in [("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q")]:
                require(not cli(*args, "--filter", label).strip(), "owned Compose resource left over: " + str(args))

        write_project()
        cleanup.callback(compose, "down", "-v")
        require(gateway(sock, "GET", "/images/" + compose_ref + "/json")[0] == 404, "Compose test tag exists locally")
        count = requests.stat().st_size
        require("never" in compose("up", "-d", success=False), "expected a missing-cache policy error")
        require(requests.stat().st_size == count, "pull_policy never contacted the registry")
        empty_project()
        if challenge == "basic":
            del service["pull_policy"]
        else:
            service["pull_policy"] = "missing"
        write_project()
        compose("up", "-d", "--wait")
        require(requests.stat().st_size > count, "Compose pull did not contact the registry")
        record = json.loads(cli("image", "inspect", compose_ref))[0]
        require(record["Config"]["Labels"].get(LABEL) == marker and record["RootFS"]["Layers"] == [layer],
                "Compose pulled the wrong image")
        state = json.loads(cli("inspect", project + "-fixture-1"))[0]["State"]
        require(state["Running"], "Compose workload did not reach running")
        compose("down", "-v")
        empty_project()
        print("PASS  Compose never made zero registry requests and zero resources, then "
              + service.get("pull_policy", "default") + " pulled and ran the remote-only tag", flush=True)

        partial = RegistryControl(host, cert, password, challenge, repo + "-partial")
        arm, original_digest = seed_partial(partial, archive, marker)
        source, target = partial_name + ":multi", partial_name + ":narrowed"
        cli("pull", "--platform=linux/arm64", source)
        cli("tag", source, target)
        published_path = partial.path + "/manifests/narrowed"
        puts = Path(str(requests) + ".manifests")
        before = puts.read_text().splitlines().count(published_path)
        output = cli("push", target)
        require("Pushed available platforms: linux/arm64" in output, "missing narrowed-platform status: " + safe(output))
        require(puts.read_text().splitlines().count(published_path) == before + 1, "target tag was updated multiple times")
        narrowed, media, narrowed_digest = partial.read_manifest("narrowed")
        require(media == OCI + "index.v1+json" and narrowed_digest != original_digest, "push did not narrow the index")
        children = json.loads(narrowed)["manifests"]
        require(len(children) == 1 and children[0]["digest"] == arm["digest"]
                and children[0]["platform"]["architecture"] == "arm64", "push changed the selected ARM64 child")
        child, _, _ = partial.read_manifest(children[0]["digest"])
        with tarfile.open(archive) as layout:
            for desc in [json.loads(child)["config"], *json.loads(child)["layers"]]:
                with partial.request("GET", partial.path + "/blobs/" + desc["digest"]) as response:
                    data = response.read()
                require(data == layout.extractfile("blobs/" + desc["digest"].replace(":", "/")).read(),
                        "pushed config or layer bytes differ")
        cli("push", target)
        require(partial.read_manifest("narrowed")[2] == narrowed_digest, "repeated push changed the index digest")
        print("PASS  Repeated authenticated push preserved the ARM64-only index " + narrowed_digest, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dockair", type=Path, default=FIXTURE.parents[3] / ".build/debug/dockair")
    parser.add_argument("--registry-bin", type=Path, help="prebuilt registry fixture (default: build using Go)")
    parser.add_argument("--challenge", choices=["basic", "bearer", "both", "tokens", "keychain"], default="both")
    parser.add_argument("--distribution-sdk", type=Path, metavar="PYTHON",
                        help="test only Docker SDK distribution inspection using this Python with docker installed")
    parser.add_argument("--compose-refresh", choices=["docker", "dockair"],
                        help="test timed image refreshes with the selected Compose client")
    parser.add_argument("--classic-build", action="store_true",
                        help="test only classic builds from private bases (needs a running Apple builder)")
    parser.add_argument("--oras", type=Path, help="absolute ORAS 1.4.x or 1.5.x executable for the opt-in tokens case")
    args = parser.parse_args()
    if args.compose_refresh:
        require(not args.distribution_sdk and args.challenge in ("basic", "both"),
                "--compose-refresh uses the basic challenge and a separate private registry")
        args.challenge = "basic"
    if args.distribution_sdk:
        require(args.distribution_sdk.is_file() and args.challenge in ("basic", "bearer", "both"),
                "--distribution-sdk needs a Docker SDK interpreter and the basic, bearer or both challenge")
    if args.classic_build:
        require(not args.distribution_sdk and not args.compose_refresh and args.challenge != "keychain",
                "--classic-build runs alone with the basic, bearer, both or tokens challenge")
    if args.challenge == "tokens":
        require(args.oras and args.oras.is_absolute() and os.access(args.oras, os.X_OK),
                "--challenge tokens needs --oras /absolute/path/to/oras")
    require(args.dockair.is_file() and shutil.which("docker"), "build DockAir and install the Docker CLI first")
    with tempfile.TemporaryDirectory(prefix="dockair-reg-", dir="/private/tmp") as directory:
        work = Path(directory)
        keychain_helper = build_osxkeychain(work) if args.challenge == "keychain" else None
        registry = args.registry_bin or work / "registry"
        if not args.registry_bin:
            subprocess.run(["go", "build", "-mod=readonly", "-o", str(registry), "."], cwd=FIXTURE, check=True, timeout=180)
        guest = work / "fixture"
        subprocess.run(["go", "build", "-mod=readonly", "-trimpath", "-ldflags=-s -w", "-o", str(guest), "./guest"],
                       cwd=FIXTURE, check=True, timeout=180, env=dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0"))
        for mode in ["basic", "bearer"] if args.challenge == "both" else [args.challenge]:
            print("Testing HTTPS " + mode.capitalize() + " challenge", flush=True)
            directory = work / mode
            directory.mkdir()
            verify(directory, args.dockair.resolve(), registry.resolve(), guest, mode, args.oras, keychain_helper,
                   args.distribution_sdk.absolute() if args.distribution_sdk else None, args.compose_refresh,
                   args.classic_build)
    print("PASS  Disposable native image tags, registry, credentials and local TLS material cleaned up")


if __name__ == "__main__":
    main()
