// Verify a credential-helper pull through a selected DockAir gateway. Node.js 26.
import { execFile, execFileSync } from "node:child_process";
import { accessSync, constants, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { get } from "node:http";
import { tmpdir } from "node:os";
import { delimiter, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs, promisify } from "node:util";

const hubHosts = ["docker.io", "registry-1.docker.io", "index.docker.io"];
const helperKeyForHub = "https://index.docker.io/v1/";
const execute = promisify(execFile);
const usage = "node scripts/verify-private-pull.mjs --image HOST/REPOSITORY@sha256:DIGEST --helper SUFFIX --socket /path/to/docker.sock [--platform linux/arm64|linux/amd64]";
const mediaTypes = ["application/vnd.oci.image.index.v1+json", "application/vnd.oci.image.manifest.v1+json",
  "application/vnd.docker.distribution.manifest.list.v2+json", "application/vnd.docker.distribution.manifest.v2+json"].join(", ");

export function privateImage(image) {
  const match = /^([a-z0-9.-]+)\/([^@]+)@(sha256:[0-9a-f]{64})$/.exec(image);
  if (!match) throw Error("Supply a fully qualified registry/repository@sha256 digest.");
  const [, host, repo, digest] = match;
  if (repo.length > 255 || !repo.split("/").every(part => /^[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*$/.test(part))) {
    throw Error("Invalid repository path. Use a digest without a tag.");
  }
  const hub = hubHosts.includes(host);
  const ecr = /^\d{12}\.dkr\.ecr(?:-fips)?\.[a-z0-9-]+-\d+\.amazonaws\.com(?:\.cn)?$/.test(host);
  if (!hub && host !== "ghcr.io" && !ecr) throw Error("Use an explicit Docker Hub, GHCR or private ECR image.");
  if (!ecr && !repo.includes("/")) throw Error("Include the registry owner's namespace.");
  return { image: (hub ? "docker.io" : host) + "/" + repo + "@" + digest, digest, repo,
    host: hub ? "registry-1.docker.io" : host, helperKey: hub ? helperKeyForHub : host,
    provider: hub ? "Docker Hub" : ecr ? "ECR" : "GHCR" };
}

// The first HTTP 401 is also normal for public Docker Hub and GHCR images.
// Follow the provider's anonymous token exchange before accepting a denial.
export async function requirePrivate(ref, request = fetch) {
  const manifest = "https://" + ref.host + "/v2/" + ref.repo + "/manifests/" + ref.digest;
  const get = async (url, headers) => {
    try { return await request(url, { headers, redirect: "manual", credentials: "omit", signal: AbortSignal.timeout(15_000) }); }
    catch { throw Error("Anonymous registry request failed. Check network access and TLS."); }
  };
  const check = async token => {
    const headers = { Accept: mediaTypes };
    if (token) headers.Authorization = "Bearer " + token;
    const res = await get(manifest, headers);
    await res.body?.cancel();
    if (res.ok) throw Error("The manifest is publicly readable. Select a private image.");
    if (![401, 403, 404].includes(res.status)) throw Error("Unexpected anonymous manifest HTTP status " + res.status);
    return res;
  };
  const first = await check();
  if (first.status !== 401) return first.status;
  const challenge = first.headers.get("www-authenticate") ?? "";
  if (ref.provider === "ECR" && /^Basic\s/i.test(challenge)) return 401;
  const realm = /^Bearer\s/i.test(challenge) && /\brealm="([^"]+)"/i.exec(challenge)?.[1];
  if (!realm) throw Error("The registry returned an unsupported anonymous authentication challenge.");
  let url;
  try { url = new URL(realm); } catch { throw Error("Invalid anonymous token realm."); }
  const allowed = ref.provider === "Docker Hub" ? "auth.docker.io" : ref.host;
  if (url.origin !== "https://" + allowed || url.username || url.password || url.search || url.hash) {
    throw Error("Unexpected anonymous token realm.");
  }
  const service = /\bservice="([^"]+)"/i.exec(challenge)?.[1];
  if (service) url.searchParams.set("service", service);
  url.searchParams.set("scope", "repository:" + ref.repo + ":pull");
  const exchange = await get(url, {});
  if (!exchange.ok) {
    await exchange.body?.cancel();
    if ([401, 403].includes(exchange.status)) return exchange.status;
    throw Error("Unexpected anonymous token exchange HTTP status " + exchange.status);
  }
  const body = await exchange.json().catch(() => null);
  const token = body?.token || body?.access_token;
  if (typeof token !== "string" || !token || token.length > 64 * 1024 || /[^\x21-\x7e]/.test(token)) {
    throw Error("Anonymous token exchange returned an invalid token.");
  }
  return (await check(token)).status;
}

function lookup(name, path) {
  for (const dir of path.split(delimiter)) {
    const binary = resolve(dir, name);
    try { accessSync(binary, constants.X_OK); return binary; } catch {}
  }
  throw Error("Required executable was not found: " + name);
}

// Runs only as Docker's temporary helper. Its stdout goes solely to Docker.
function helperGet(action) {
  if (action !== "get") throw Error("Only credential lookup is permitted.");
  const key = readFileSync(0, "utf8").trimEnd();
  const env = process.env;
  if (key !== env.DOCKAIR_VERIFY_AUTHORITY) throw Error("Unexpected credential authority.");
  try {
    const data = execFileSync(env.DOCKAIR_VERIFY_HELPER, ["get"], {
      input: key + "\n", stdio: ["pipe", "pipe", "ignore"], timeout: 60_000, maxBuffer: 128 * 1024,
    });
    const entry = JSON.parse(data);
    if (typeof entry.Username !== "string" || !entry.Username || typeof entry.Secret !== "string" || !entry.Secret) throw Error();
    writeFileSync(env.DOCKAIR_VERIFY_GET, "get\n", { mode: 0o600 });
    process.stdout.write(data);
  } catch { throw Error("The selected helper did not return usable credentials for this registry."); }
}

async function inspectNativeImage(image) {
  try {
    const native = lookup("container", process.env.PATH ?? "");
    return (await execute(native, ["image", "inspect", image], { encoding: "utf8", timeout: 30_000, maxBuffer: 8 * 1024 * 1024 })).stdout;
  } catch { throw Error("Could not read the pinned image from the local Apple Container store. Check container is on PATH and uses the gateway's store."); }
}

function selectedPlatform(value = "linux/arm64") {
  if (value !== "linux/arm64" && value !== "linux/amd64") throw Error("Use --platform linux/arm64 or linux/amd64.");
  return value;
}

async function inspectPlatform(socket, target) {
  // DockAir's v1.45 inspect accepts a platform. An unqualified inspect prefers arm64 for a mixed index.
  const path = "/v1.45/images/" + target.image + "/json?platform=" + encodeURIComponent(target.platform);
  const response = await new Promise((resolve, reject) => {
    get({ socketPath: socket, path, agent: false, signal: AbortSignal.timeout(30_000) }, resolve).on("error", reject);
  });
  try {
    if (response.statusCode !== 200) throw Error();
    const chunks = [];
    let bytes = 0;
    for await (const chunk of response) {
      bytes += chunk.length;
      if (bytes > 8 * 1024 * 1024) throw Error();
      chunks.push(chunk);
    }
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } finally { response.destroy(); }
}

export async function verifyInspection(output, target, readNative = inspectNativeImage) {
  const platform = selectedPlatform(target.platform);
  let id, digests, os, arch, variant;
  try {
    [id, digests, os, arch, variant] = typeof output === "string"
      ? output.trim().split("\n").map(line => JSON.parse(line))
      : [output.Id, output.RepoDigests, output.Os, output.Architecture, output.Variant];
  }
  catch { throw Error("DockAir returned invalid image inspection output."); }
  const aliases = target.provider === "Docker Hub" ? [...hubHosts.map(h => h + "/" + target.repo), target.repo] : [target.host + "/" + target.repo];
  const pins = aliases.map(repo => repo + "@" + target.digest);
  if (typeof id !== "string" || !/^sha256:[0-9a-f]{64}$/.test(id) || !Array.isArray(digests) || !pins.some(pin => digests.includes(pin))) {
    throw Error("The imported repository or descriptor digest differs from the requested image.");
  }
  const matchesVariant = value => value == null || (arch === "arm64" ? value === "v8" : value === "" || value === "v1");
  if (os + "/" + arch !== platform || !matchesVariant(variant)) throw Error("The inspected image is not " + platform + ".");
  if (id === target.digest) return;

  // Apple wraps a standalone manifest in a new local OCI index. Join its read-only content
  // to Docker's inspection on both the repository pin and the immutable local index digest.
  const nativeOutput = await readNative(target.image);
  let records;
  try { records = JSON.parse(nativeOutput); } catch { throw Error("Apple Container returned invalid image inspection output."); }
  const image = Array.isArray(records) && records.length === 1 ? records[0] : null;
  const root = image?.configuration?.descriptor;
  if (!pins.includes(image?.configuration?.name) || root?.digest !== id || root?.mediaType !== "application/vnd.oci.image.index.v1+json") {
    throw Error("Apple Container did not return the same pinned repository and local image index.");
  }
  const manifest = Array.isArray(image.variants) && image.variants.length === 1 ? image.variants[0] : null;
  if (manifest?.digest !== target.digest || manifest.platform?.os !== os || manifest.platform?.architecture !== arch
      || !matchesVariant(manifest.platform.variant)) {
    throw Error("The local index does not contain the requested single " + platform + " manifest digest.");
  }
}

export async function verifyPull({ image, helper, socket, platform }, request = fetch) {
  const target = { ...privateImage(image), platform: selectedPlatform(platform) };
  if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(helper ?? "")) throw Error("Supply a Docker credential helper suffix.");
  if (!socket || !isAbsolute(socket)) throw Error("Supply the absolute path to your DockAir Unix socket.");
  const path = process.env.PATH ?? "";
  const executable = lookup("docker-credential-" + helper, path);
  const docker = lookup("docker", path);
  const directory = mkdtempSync(join(tmpdir(), "dockair-private-pull-"));
  try {
    const suffix = "dockair-private-verify";
    const marker = join(directory, "helper-get");
    const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith("DOCKER_")));
    Object.assign(env, { DOCKER_CONFIG: directory, PATH: directory + delimiter + path, AWS_ECR_DISABLE_CACHE: "true",
      DOCKAIR_VERIFY_NODE: process.execPath, DOCKAIR_VERIFY_SCRIPT: fileURLToPath(import.meta.url),
      DOCKAIR_VERIFY_HELPER: executable, DOCKAIR_VERIFY_AUTHORITY: target.helperKey, DOCKAIR_VERIFY_GET: marker });
    writeFileSync(join(directory, "config.json"), JSON.stringify({ credHelpers: { [target.helperKey]: suffix } }), { mode: 0o600 });
    writeFileSync(join(directory, "docker-credential-" + suffix),
      '#!/bin/sh\nexec "$DOCKAIR_VERIFY_NODE" "$DOCKAIR_VERIFY_SCRIPT" --helper-action "$@"\n', { mode: 0o700 });
    const run = args => {
      const execution = execute(docker, ["--host", "unix://" + socket, ...args], {
        env, encoding: "utf8", timeout: 600_000, maxBuffer: 2 * 1024 * 1024,
      });
      execution.child.stdin.end();
      return execution.then(result => result.stdout);
    };
    let components;
    try { components = await run(["version", "--format", "{{range .Server.Components}}{{println .Name}}{{end}}"]); }
    catch { throw Error("Could not contact the Docker API at the selected Unix socket."); }
    if (!components.split(/\r?\n/).includes("DockAir")) throw Error("The selected socket did not identify itself as DockAir.");
    const anonymousStatus = await requirePrivate(target, request);
    try { await run(["pull", "--quiet", "--platform=" + target.platform, target.image]); }
    catch (error) {
      if (!existsSync(marker)) throw Error("Docker pull failed without a successful read from the selected helper.");
      const status = /\bHTTP ([45][0-9]{2})\b/.exec(error.stderr ?? "")?.[1];
      throw Error("Authenticated pull failed" + (status ? " (HTTP " + status + ")" : "") + ". Check registry access, credentials and platform.");
    }
    if (!existsSync(marker)) throw Error("Docker did not use the selected credential helper.");
    let details;
    try { details = await inspectPlatform(socket, target); }
    catch { throw Error("DockAir could not inspect the pulled image."); }
    await verifyInspection(details, target);
    return { provider: target.provider, image: target.image, platform: target.platform, helper, anonymousStatus };
  } finally { rmSync(directory, { recursive: true, force: true }); }
}

if (import.meta.main) {
  try {
    if (process.argv[2] === "--helper-action") helperGet(process.argv[3]);
    else {
      const { values } = parseArgs({ options: { image: { type: "string" }, helper: { type: "string" },
        socket: { type: "string" }, platform: { type: "string" }, help: { type: "boolean" } } });
      if (values.help) console.log(usage);
      else console.log(JSON.stringify(await verifyPull(values), null, 2));
    }
  } catch (error) {
    console.error(error.code?.startsWith("ERR_PARSE_ARGS") ? usage : error.message);
    process.exitCode = 1;
  }
}
