#!/usr/bin/env python3
"""Native test helper for a Docker-driver push to an authenticated, disposable registry."""
import contextlib
import http.server
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error

HERE = Path(__file__).resolve().parent
REG = runpy.run_path(str(HERE / "verify-registry-credentials.py"))
require, stop, gateway = (REG[key] for key in ("require", "stop", "gateway"))


class TLSLoopbackServer(http.server.ThreadingHTTPServer):
    def finish_request(self, connection, address):
        # A client can preconnect before sending its TLS hello. Accept subsequent sockets immediately.
        connection.settimeout(15)
        with self.tls.wrap_socket(connection, server_side=True) as secured:
            super().finish_request(secured, address)


class RegistryBridge(http.server.BaseHTTPRequestHandler):
    """Expose guest loopback via TLS on Mac loopback, without modifying guest or host trust."""
    def log_message(self, *args):
        pass

    def forward(self):
        require("Transfer-Encoding" not in self.headers, "unsupported bridge request framing")
        size = int(self.headers.get("Content-Length", 0))
        require(0 <= size < 32 << 20, "unexpected registry request size")
        headers = [(k, v) for k, v in self.headers.items() if k.lower() != "connection"]
        head = [self.command + " " + self.path + " HTTP/1.1", *[f"{k}: {v}" for k, v in headers], "Connection: close", "", ""]
        request = "\r\n".join(head).encode("latin-1") + self.rfile.read(size)
        result = subprocess.run(["container", "exec", "-i", "buildkit", "nc", "-w", "10", "127.0.0.1",
                                 str(self.server.server_port)], input=request, capture_output=True, timeout=20, check=True)
        require(result.stdout.startswith(b"HTTP/1."), "no HTTP response from the guest registry")
        self.wfile.write(result.stdout)
        self.close_connection = True

    do_GET = do_HEAD = do_POST = do_PUT = forward


def verify(work, context, token, binary, cache_worker_socket=None, private_from=False):
    password = secrets.token_urlsafe(32)
    guest = "/tmp/dockair-push-" + token
    repo = "dockair/push-" + token
    name = "push-" + token
    config = work / "docker"
    plugins = config / "cli-plugins"
    plugins.mkdir(parents=True)
    (plugins / "docker-buildx").symlink_to(shutil.which("docker-buildx"))
    (config / "config.json").write_text(json.dumps({"credsStore": "dockair-fixture"}))
    sock = work / "engine.sock"
    ca, key = work / "ca.pem", work / "key.pem"
    cert_config = work / "tls.cnf"
    cert_config.write_text(
        "[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n"
        "[ext]\nsubjectAltName=IP:127.0.0.1,DNS:localhost\nbasicConstraints=critical,CA:TRUE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\nextendedKeyUsage=serverAuth\n")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", str(cert_config),
                    "-keyout", str(key), "-out", str(ca)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    env = {k: os.environ[k] for k in ("HOME", "USER", "PATH", "TMPDIR", "LANG", "LC_ALL") if k in os.environ}
    env.update(DOCKER_CONFIG=str(config), DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", SSL_CERT_FILE=str(ca),
               DOCKAIR_FIXTURE_CREDENTIALS=str(work / "credentials.json"),
               PATH=str(REG["FIXTURE"]) + os.pathsep + env["PATH"], NO_PROXY="127.0.0.1,localhost")
    registry = work / "registry"
    subprocess.run(["go", "build", "-trimpath", "-o", str(registry), "."], cwd=REG["FIXTURE"],
                   env=dict(env, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0", GOTOOLCHAIN="local", GOPROXY="off"),
                   check=True, timeout=90)

    def docker(*args, data=None, success=True):
        result = subprocess.run(["docker", *args], env=env, capture_output=True, input=data, timeout=120)
        output = (result.stdout + result.stderr).decode(errors="replace")
        require(password not in output, "registry credential appeared in Docker output")
        require((result.returncode == 0) == success, "docker " + args[0] + ": " + output[-6000:])
        return result.stdout.decode() if success else output

    def cli(*args, **kwargs):
        return docker("--context", name, *args, **kwargs)

    def guest_sh(script, *args, **kwargs):
        return subprocess.run(["container", "exec", "-i", "buildkit", "sh", "-ec", script, "fixture", guest, *args],
                              check=True, capture_output=True, timeout=30, **kwargs)

    with contextlib.ExitStack() as cleanup:
        log = cleanup.enter_context((work / "gateway.log").open("w"))
        daemon = subprocess.Popen([str(binary), "serve", "--data-dir", str(work / "state"), "--socket", str(sock)],
                                  env=env, stdout=log, stderr=subprocess.STDOUT)
        cleanup.callback(stop, daemon)
        for _ in range(150):
            try:
                if gateway(sock, "GET", "/_ping") == (200, b"OK"):
                    break
            except OSError:
                time.sleep(.1)
        else:
            raise RuntimeError("private Docker gateway did not start")
        docker("context", "create", name, "--docker", "host=unix://" + str(sock))
        driver = cli("buildx", "inspect", name)
        require("Driver: docker" in [" ".join(line.split()) for line in driver.splitlines()], "expected the Docker driver")
        server = TLSLoopbackServer(("127.0.0.1", 0), RegistryBridge)
        cleanup.callback(server.server_close)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        tls.set_alpn_protocols(["http/1.1"])
        server.tls = tls
        port = str(server.server_port)
        host = "127.0.0.1:" + port
        prefix = host + "/" + repo + ":"
        guest_sh('umask 077; mkdir "$1"; cat > "$1/registry"; chmod 700 "$1/registry"', input=registry.read_bytes())
        def remove_guest():
            guest_sh('if test -f "$1/pid"; then read pid < "$1/pid"; '
                     'if test "$(readlink "/proc/$pid/exe")" = "$1/registry"; then kill "$pid"; fi; fi; rm -rf "$1"')
        cleanup.callback(remove_guest)
        read_log = 'export DOCKAIR_FIXTURE_READ_LOG="$1/registry-reads"; ' if private_from else ''
        command = ('IFS= read -r DOCKAIR_FIXTURE_PASSWORD; export DOCKAIR_FIXTURE_PASSWORD; '
                   'export DOCKAIR_FIXTURE_HTTP_PORT="$2" DOCKAIR_FIXTURE_REQUESTS="$1/requests"; '
                   f'{read_log}echo $$ > "$1/pid"; exec "$1/registry" "" "" basic')
        proc = subprocess.Popen(["container", "exec", "-i", "buildkit", "sh", "-ec", command, "fixture", guest, port],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
        cleanup.callback(stop, proc)
        proc.stdin.write((password + "\n").encode())
        proc.stdin.close()
        require(proc.stdout.readline().decode().strip() == host, "guest registry failed to bind")
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        cleanup.callback(thread.join, 5)
        cleanup.callback(server.shutdown)
        control = REG["RegistryControl"](host, ca, password, "basic", repo)
        if private_from:
            def registry_reads():
                return guest_sh('cat "$1/registry-reads"').stdout.decode().splitlines()

            def login():
                cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())

            helper = runpy.run_path(str(HERE / "tests/fixtures/registry-credentials/private_from.py"))
            helper["verify"](work, context, control, cli, name, prefix, REG, login, registry_reads,
                             lambda ref: gateway(sock, "GET", "/images/" + ref + "/json")[0])
            return
        if cache_worker_socket is not None:
            helper = runpy.run_path(str(HERE / "tests/fixtures/registry-credentials/managed_cache.py"))
            cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())
            helper["verify"](work, context, token, control, cli, name, prefix, cache_worker_socket)
            return

        def manifest_absent(tag):
            try:
                control.read_manifest(tag)
            except urllib.error.HTTPError as error:
                require(error.code == 404, "unexpected registry status " + str(error.code))
            else:
                raise RuntimeError("unexpected published tag " + tag)

        def build(tag, *opts, success=True, default_provenance=False, platforms="linux/arm64,linux/amd64"):
            provenance = [] if default_provenance else ["--provenance=false"]
            return cli("buildx", "build", "--builder", name, "--platform", platforms, "--network", "none",
                       "--progress", "plain", *provenance, "-t", prefix + tag, *opts, str(context), success=success)

        def blob(desc):
            with control.request("GET", control.path + "/blobs/" + desc["digest"]) as response:
                body = response.read()
            require(len(body) == desc["size"] and REG["digest"](body) == desc["digest"], "registry blob mismatch")
            return body

        def verify_files(tag, **opts):
            iid, meta = work / (tag + ".iid"), work / (tag + ".json")
            build(tag, "--push", "--iidfile", str(iid), "--metadata-file", str(meta), **opts)
            body, media_type, digest = control.read_manifest(tag)
            record = json.loads(meta.read_text())
            require(iid.read_text().strip() == digest == record["containerimage.digest"] and
                    record["containerimage.descriptor"]["digest"] == digest, "wrong remote Buildx descriptor")
            return json.loads(body), digest

        def request_count():
            return int(guest_sh('wc -c < "$1/requests"').stdout)


        manifest_absent("published")
        requests_before = request_count()
        denied = build("denied", "--push", success=False)
        require(any(s in denied.lower() for s in ("401", "unauthorized", "authorization", "credentials")),
                "push was not rejected by registry auth: " + denied[-2000:])
        require(request_count() > requests_before, "failed solve never contacted the registry")
        manifest_absent("denied")
        denied_local = gateway(sock, "GET", "/images/" + prefix + "denied/json")[0]
        require(denied_local == 200, "default local tag was lost when the registry rejected the push")
        print(f"Anonymous Docker-driver --push reached the registry and was rejected; local image HTTP {denied_local}", flush=True)
        cli("login", host, "-u", "fixture", "--password-stdin", data=(password + "\n").encode())
        iid, meta = work / "iid", work / "metadata"
        build("published", "--push", "-t", prefix + "also", "--iidfile", str(iid), "--metadata-file", str(meta))
        raw, media, root = control.read_manifest("published")
        require(control.read_manifest("also")[2] == root, "published tags disagree")
        require(iid.read_text().strip() == root == json.loads(meta.read_text())["containerimage.digest"],
                "Buildx iid or metadata differs from the registry root")
        children = {m["platform"]["architecture"]: m for m in json.loads(raw)["manifests"]}
        require(set(children) == {"arm64", "amd64"}, "registry lost a runnable platform")
        for arch, child in children.items():
            manifest, _, digest = control.read_manifest(child["digest"])
            require(digest == child["digest"], "registry child manifest digest mismatch")
            for desc in [json.loads(manifest)["config"], *json.loads(manifest)["layers"]]:
                blob(desc)
            print(arch + " registry manifest " + digest, flush=True)
        for tag in ("published", "also"):
            archive = work / (tag + ".tar")
            cli("image", "save", "-o", str(archive), prefix + tag)
            digests = runpy.run_path(str(HERE / "verify-multiplatform-oci.py"))["verify"](
                archive, prefix + tag, token, context)
            require(digests[0] == root, "published and locally stored index digests disagree")
        print("Both published tags, Buildx IID and metadata match " + root, flush=True)
        def remove_workloads():
            for arch in ("arm64", "amd64"):
                container_name = name + "-" + arch
                status, _ = gateway(sock, "GET", "/containers/" + container_name + "/json")
                if status == 200:
                    cli("rm", "-f", container_name)
                else:
                    require(status == 404, "failed to inspect owned workload for cleanup")
        cleanup.callback(remove_workloads)
        # A registry-only tag proves each platform pull fetches the published bytes independently.
        for arch, machine in (("arm64", "aarch64"), ("amd64", "x86_64")):
            tag = "remote-" + arch
            control.write_manifest(tag, media, raw)
            require(gateway(sock, "GET", "/images/" + prefix + tag + "/json")[0] == 404, "pull tag already exists")
            cli("pull", "--platform", "linux/" + arch, prefix + tag)
            actual = cli("run", "--rm", "--name", name + "-" + arch, "--pull=never", "--network", "none", "--platform", "linux/" + arch,
                         "--memory", "256m", "--cpus", "1", prefix + tag).strip()
            require(actual == f"matrix {token} linux/{arch} {machine}", "wrong guest output: " + actual)
            print(actual, flush=True)
        attested, attested_root = verify_files("attested", default_provenance=True)
        runnable = {m["digest"] for m in attested["manifests"] if m["platform"]["os"] == "linux"}
        require(len(runnable) == 2, "missing runnable manifests")
        subjects = set()
        for m in attested["manifests"]:
            if m["platform"] == {"os": "unknown", "architecture": "unknown"}:
                subject = m["annotations"]["vnd.docker.reference.digest"]
                manifest = json.loads(control.read_manifest(m["digest"])[0])
                records = [json.loads(blob(layer)) for layer in manifest["layers"]
                           if layer["mediaType"] == "application/vnd.in-toto+json"]
                require(any(r["predicateType"].startswith("https://slsa.dev/provenance/") and
                            any("sha256:" + x["digest"]["sha256"] == subject for x in r["subject"])
                            for r in records), "missing matching SLSA provenance statement")
                subjects.add(subject)
        require(subjects == runnable, "provenance subjects must name the runnable manifests")
        print("Default --push published both SLSA subjects and remote root " + attested_root, flush=True)
        single, single_root = verify_files("single", platforms="linux/arm64")
        require(json.loads(blob(single["config"]))["architecture"] == "arm64", "expected an arm64 image manifest")
        require(gateway(sock, "GET", "/images/" + prefix + "single/json")[0] == 200, "missing local single tag")
        print("Single-platform --push returned the remote image manifest " + single_root, flush=True)
        build("remote-only", "--output", "type=image,push=true,store=false")
        require(control.read_manifest("remote-only")[2] == root, "registry-only build published different bytes")
        require(gateway(sock, "GET", "/images/" + prefix + "remote-only/json")[0] == 404,
                "store=false wrote a local tag")
        print("Registry-only output published the same root and left no local tag", flush=True)


if __name__ == "__main__":
    directory, token, binary, *extra = sys.argv[1:]
    require(not extra or extra == ["--private-from"] or len(extra) == 2 and extra[0] == "--cache-worker",
            "invalid managed registry fixture arguments")
    require(len(token) == 20 and all(c in "0123456789abcdef" for c in token), "invalid fixture ID")
    with tempfile.TemporaryDirectory(prefix="dapush-", dir="/private/tmp") as work:
        verify(Path(work), Path(directory) / "context", token, Path(binary).resolve(),
               cache_worker_socket=extra[1] if len(extra) == 2 else None, private_from=extra == ["--private-from"])
