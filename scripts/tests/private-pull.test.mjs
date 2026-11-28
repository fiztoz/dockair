import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { privateImage, requirePrivate, verifyInspection, verifyPull } from "../verify-private-pull.mjs";

const digest = "sha256:" + "a".repeat(64);
const image = "docker.io/team/release@" + digest;
const hub = privateImage(image);
const gh = privateImage("ghcr.io/team/release@" + digest);
const ecr = privateImage("123456789012.dkr.ecr.us-west-2.amazonaws.com/release@" + digest);
const bearer = { "www-authenticate": 'Bearer realm="https://auth.docker.io/token",service="registry.docker.io"' };
const response = (status, headers) => new Response(null, { status, headers });

test("private providers require an explicit registry and a pinned repository", () => {
  assert.equal(hub.host, "registry-1.docker.io");
  assert.equal(hub.helperKey, "https://index.docker.io/v1/");
  assert.equal(gh.helperKey, "ghcr.io");
  assert.equal(ecr.helperKey, ecr.host);
  for (const value of ["team/release@" + digest, "ghcr.io/team/release:latest", "evil.example/team/release@" + digest,
    "ghcr.io/team/../release@" + digest, "ghcr.io/team/release:tag@" + digest, "docker.io/library@" + digest]) {
    assert.throws(() => privateImage(value));
  }
});

test("anonymous bearer flow distinguishes public manifests from restricted manifests", async () => {
  for (const final of [200, 401, 404]) {
    const calls = [];
    const request = async (url, options) => {
      calls.push({ url: new URL(url), headers: options.headers });
      return [response(401, bearer), Response.json({ token: "fixture-read-token" }), response(final)][calls.length - 1];
    };
    if (final === 200) await assert.rejects(requirePrivate(hub, request), /publicly readable/);
    else assert.equal(await requirePrivate(hub, request), final);
    assert.equal(calls[1].url.origin, "https://auth.docker.io");
    assert.equal(calls[1].url.searchParams.get("scope"), "repository:team/release:pull");
    assert.equal(calls[1].url.searchParams.get("service"), "registry.docker.io");
    assert.equal(calls[1].headers.Authorization, undefined);
    assert.equal(calls[2].url.href, calls[0].url.href);
    assert.equal(calls[2].headers.Authorization, "Bearer fixture-read-token");
  }
});

test("accepts registry access denial and rejects redirects, unsupported realms, network and token errors", async () => {
  assert.equal(await requirePrivate(ecr, async () => response(401, { "www-authenticate": 'Basic realm="ECR"' })), 401);
  const responses = [response(401, { "www-authenticate": 'Bearer realm="https://ghcr.io/token"' }), response(403)];
  assert.equal(await requirePrivate(gh, async () => responses.shift()), 403);
  await assert.rejects(requirePrivate(gh, async () => response(401, bearer)), /realm/);
  await assert.rejects(requirePrivate(hub, async () => response(302)), /302/);
  await assert.rejects(requirePrivate(gh, async () => { throw Error("sensitive-network-detail"); }), /network access and TLS/);
  const invalid = [response(401, bearer), Response.json({ token: "" })];
  await assert.rejects(requirePrivate(hub, async () => invalid.shift()), /invalid token/);
});

const inspection = (id, repo, arch) => [id, [repo + "@" + digest], "linux", arch].map(v => JSON.stringify(v)).join("\n");

test("an exact root digest and platform can be verified through Docker alone", async () => {
  const noNative = () => assert.fail("root match does not require a native lookup");
  await verifyInspection(inspection(digest, "registry-1.docker.io/team/release", "arm64"), hub, noNative);
  await assert.rejects(verifyInspection(inspection(digest, "docker.io/unrelated/image", "arm64"), hub, noNative), /repository/);
  await assert.rejects(verifyInspection(inspection(digest, "team/release", "amd64"), hub, noNative), /linux\/arm64/);
  const amd = { ...hub, platform: "linux/amd64" };
  await verifyInspection(inspection(digest, "team/release", "amd64"), amd, noNative);
  await assert.rejects(verifyInspection(inspection(digest, "team/release", "arm64"), amd, noNative), /linux\/amd64/);
  await assert.rejects(verifyPull({ image, platform: "linux/ppc64le" }), /Use --platform/);
});

test("a standalone manifest must be the exact ARM child of the local index inspected by Docker", async () => {
  const root = "sha256:" + "b".repeat(64);
  const docker = inspection(root, "team/release", "arm64");
  const variant = { digest, platform: { os: "linux", architecture: "arm64" } };
  const configuration = { name: "registry-1.docker.io/team/release@" + digest,
    descriptor: { digest: root, mediaType: "application/vnd.oci.image.index.v1+json" } };
  const native = { configuration, variants: [variant] };
  const lookup = records => async ref => {
    assert.equal(ref, image, "native lookup must be by the exact requested digest");
    return JSON.stringify(records);
  };
  for (const platform of [variant.platform, { ...variant.platform, variant: "v8" }]) {
    await verifyInspection(docker, hub, lookup([{ ...native, variants: [{ digest, platform }] }]));
  }
  for (const bad of [[], [native, native], [{ ...native, configuration: { ...configuration, name: "ghcr.io/team/release@" + digest } }],
    [{ ...native, configuration: { ...configuration, descriptor: { ...configuration.descriptor, digest } } }],
    [{ ...native, configuration: { ...configuration, descriptor: { ...configuration.descriptor, mediaType: "application/vnd.oci.image.manifest.v1+json" } } }]]) {
    await assert.rejects(verifyInspection(docker, hub, lookup(bad)), /same pinned repository and local image index/);
  }
  for (const variants of [[], [variant, variant], [null], [{ ...variant, digest: root }], [{ digest }],
    [{ digest, platform: { architecture: "arm64", os: "darwin" } }], [{ digest, platform: { ...variant.platform, architecture: "amd64" } }],
    [{ digest, platform: { ...variant.platform, variant: "unknown" } }]]) {
    await assert.rejects(verifyInspection(docker, hub, lookup([{ ...native, variants }])), /manifest digest/);
  }
});

test("a wrapped amd64 manifest must match the selected repository, digest and baseline platform", async () => {
  const target = { ...gh, platform: "linux/amd64" };
  const root = "sha256:" + "b".repeat(64);
  const docker = { Id: root, RepoDigests: [gh.image], Os: "linux", Architecture: "amd64" };
  const platform = { os: "linux", architecture: "amd64" };
  const native = variants => async ref => {
    assert.equal(ref, gh.image);
    return JSON.stringify([{ configuration: { name: gh.image,
      descriptor: { digest: root, mediaType: "application/vnd.oci.image.index.v1+json" } }, variants }]);
  };
  for (const value of [platform, { ...platform, variant: "" }, { ...platform, variant: "v1" }]) {
    await verifyInspection(docker, target, native([{ digest, platform: value }]));
  }
  for (const variants of [[{ digest, platform: { os: "linux", architecture: "arm64", variant: "v8" } }],
    [{ digest, platform: { ...platform, variant: "v8" } }], [{ digest, platform: { ...platform, variant: "v3" } }],
    [{ digest: root, platform }], [{ digest, platform }, { digest, platform }]]) {
    await assert.rejects(verifyInspection(docker, target, native(variants)), /single linux\/amd64 manifest digest/);
  }
  await assert.rejects(verifyInspection({ ...docker, Architecture: "arm64" }, target, native([{ digest, platform }])), /not linux\/amd64/);
});

test("credential adapter accepts only get for the specified key and requires a nonempty credential", t => {
  const dir = mkdtempSync(join(tmpdir(), "dockair-helper-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const binary = join(dir, "fake-helper");
  const marker = join(dir, "read");
  const env = { ...process.env, DOCKAIR_VERIFY_AUTHORITY: gh.helperKey, DOCKAIR_VERIFY_HELPER: binary, DOCKAIR_VERIFY_GET: marker };
  const script = fileURLToPath(new URL("../verify-private-pull.mjs", import.meta.url));
  const run = (action, key) => spawnSync(process.execPath, [script, "--helper-action", action], { input: key, env, encoding: "utf8" });
  writeFileSync(binary, '#!/bin/sh\nprintf \'{"Username":"fixture","Secret":"dummy"}\'\n', { mode: 0o700 });
  for (const [action, key] of [["store", gh.helperKey], ["erase", gh.helperKey], ["get", "example.org"]]) {
    const rejected = run(action, key);
    assert.notEqual(rejected.status, 0);
    assert.equal(rejected.stdout, "");
    assert.ok(!existsSync(marker));
  }
  writeFileSync(binary, '#!/bin/sh\nprintf \'{"Username":"fixture","Secret":""}\'\n');
  assert.notEqual(run("get", gh.helperKey).status, 0);
  assert.ok(!existsSync(marker));
  writeFileSync(binary, '#!/bin/sh\nprintf \'{"Username":"fixture","Secret":"dummy"}\'\n');
  const got = run("get", gh.helperKey);
  assert.equal(got.status, 0);
  assert.equal(got.stderr, "");
  assert.equal(JSON.parse(got.stdout).Secret, "dummy");
  assert.ok(existsSync(marker));
});

const installedDocker = process.env.PATH.split(":").some(dir => existsSync(join(dir, "docker")));
test("installed Docker CLI uses the scoped helper for all three registries and propagates pull failures despite a cached digest", { skip: !installedDocker }, async t => {
  const dir = mkdtempSync("/tmp/dockair-pull-test-");
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const socket = join(dir, "docker.sock");
  const paths = [];
  let credential;
  let current = hub;
  let rejectPull = false;
  let component = "DockAir";
  let pullPlatform, inspectPlatform;
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    const route = decodeURIComponent(url.pathname).replace(/^\/v1\.\d+/, "");
    paths.push([req.method, route]);
    res.setHeader("API-Version", "1.45");
    res.setHeader("Content-Type", "application/json");
    if (route === "/_ping") return res.end("OK");
    if (route === "/version") return res.end(JSON.stringify({ Version: "26.1.0", ApiVersion: "1.45", Components: [{ Name: component, Version: "test" }] }));
    if (route === "/images/create" && req.method === "POST") {
      pullPlatform = url.searchParams.get("platform");
      credential = JSON.parse(Buffer.from(req.headers["x-registry-auth"], "base64url"));
      if (rejectPull) return res.end(JSON.stringify({ error: "registry HTTP 404: synthetic-secret-detail",
        errorDetail: { message: "registry HTTP 404: synthetic-secret-detail" } }) + "\n");
      return res.end(JSON.stringify({ status: "Image is up to date" }) + "\n");
    }
    if (route.startsWith("/images/") && route.endsWith("/json")) {
      inspectPlatform = url.searchParams.get("platform");
      // An unqualified inspection of a multi-platform index would prefer arm64.
      const arch = inspectPlatform === "linux/amd64" ? "amd64" : "arm64";
      return res.end(JSON.stringify({ Id: digest, RepoDigests: [current.image], Os: "linux", Architecture: arch }));
    }
    res.writeHead(404).end("{}");
  });
  await new Promise((done, reject) => server.once("error", reject).listen(socket, done));
  t.after(() => new Promise(done => server.close(done)));
  const helper = join(dir, "docker-credential-offline-test");
  writeFileSync(helper, '#!/bin/sh\nprintf \'{"Username":"fixture","Secret":"dummy"}\'\n', { mode: 0o700 });
  const path = process.env.PATH;
  process.env.PATH = dir + ":" + path;
  t.after(() => { process.env.PATH = path; });
  const verify = platform => verifyPull({ image: current.image, helper: "offline-test", socket, platform }, async () => response(403));
  await assert.rejects(verifyPull({ image, helper: "dockair-missing-fixture-helper", socket }), /executable was not found/);
  component = "Other engine";
  await assert.rejects(verify(), /did not identify itself as DockAir/);
  assert.ok(paths.every(([method]) => method === "HEAD" || method === "GET"));
  component = "DockAir";
  for (current of [hub, gh, ecr]) {
    const result = await verify();
    assert.equal(result.image, current.image);
    assert.equal(result.platform, "linux/arm64");
    assert.equal(pullPlatform, result.platform);
    assert.equal(inspectPlatform, result.platform);
    assert.equal(result.anonymousStatus, 403);
    assert.equal(credential.username, "fixture");
    assert.equal(credential.password, "dummy");
    assert.equal(credential.serveraddress, current.helperKey);
    assert.deepEqual(paths.filter(([method]) => !["HEAD", "GET"].includes(method)), [["POST", "/images/create"]]);
    paths.length = 0;
  }
  current = gh;
  const amd = await verify("linux/amd64");
  assert.equal(amd.platform, "linux/amd64");
  assert.equal(pullPlatform, amd.platform);
  assert.equal(inspectPlatform, amd.platform);
  paths.length = 0;
  rejectPull = true;
  await assert.rejects(verify(), error => /HTTP 404/.test(error.message) && !error.message.includes("synthetic-secret-detail"));
  assert.ok(paths.some(([method, route]) => method === "POST" && route === "/images/create"));
  assert.ok(!paths.some(([, route]) => route.endsWith("/json")));
});
