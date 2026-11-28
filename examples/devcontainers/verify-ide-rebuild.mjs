// Drive the installed Dev Containers extension through the isolated stock VS Code client.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, readFile, realpath, rename, stat, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { checkRebuildDatabase, checkRebuildHooks } from "./verify-ide-compose-rebuild.mjs";

const execute = promisify(execFile);
const example = dirname(fileURLToPath(import.meta.url));
const options = { timeout: 45_000, maxBuffer: 12 * 1024 * 1024 };
const note = ".dockair-rebuild-note.txt";
const baked = "/opt/dockair-rebuild-marker";
const ownerLabel = "com.dockair.tests.editor-rebuild.owner";
const base = "mcr.microsoft.com/devcontainers/base:alpine3.22";
const composeBase = "python:3.12-alpine";
const composeDockerfile = join(example, "../compose-development/Dockerfile");

async function dockerfile(owner, marker, compose) {
  const original = compose ? await readFile(composeDockerfile, "utf8") : `FROM ${base}\n`;
  return original + `LABEL ${ownerLabel}="${owner}"\nRUN printf '%s\\n' '${marker}' > ${baked}\n`;
}

export async function prepareRebuild(workspace, compose = false) {
  const rebuild = { owner: randomUUID(), before: randomUUID(), after: randomUUID(), base: compose ? composeBase : base };
  if (compose) {
    const path = join(workspace, "Dockerfile");
    assert.equal(await readFile(path, "utf8"), await readFile(composeDockerfile, "utf8"));
    await writeFile(path, await dockerfile(rebuild.owner, rebuild.before, true));
    return rebuild;
  }
  const directory = join(workspace, ".devcontainer");
  await mkdir(directory, { mode: 0o700 });
  await writeFile(join(directory, "Dockerfile"), await dockerfile(rebuild.owner, rebuild.before), { flag: "wx" });
  await writeFile(join(directory, "devcontainer.json"), JSON.stringify({
    name: "DockAir editor rebuild",
    build: { dockerfile: "Dockerfile", context: "." },
    workspaceMount: "source=${localWorkspaceFolder},target=/workspaces/dockair-workspace,type=bind",
    workspaceFolder: "/workspaces/dockair-workspace",
    runArgs: ["--cpus=2"], remoteUser: "root", updateRemoteUserUID: false,
    userEnvProbe: "none", shutdownAction: "none",
  }, null, 2), { flag: "wx" });
  return rebuild;
}

const rows = output => output.trim().split("\n").filter(Boolean).sort();
const images = async docker => rows(await docker(["image", "ls", "--no-trunc", "--format", "{{.ID}} {{.Repository}}:{{.Tag}}"]));

export async function captureRebuildInventory(docker) {
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
  const [containers, volumes, networks, tags] = await Promise.all([
    docker(["ps", "-aq", "--no-trunc"]), docker(["volume", "ls", "--format", "{{.Name}}"]),
    docker(["network", "ls", "--format", "{{.ID}} {{.Name}}"]), images(docker),
  ]);
  return { containers: rows(containers), volumes: rows(volumes), networks: rows(networks), images: tags };
}

export async function cleanRebuild(session, docker) {
  const initial = session.rebuild.baseline;
  const baselineIDs = new Set(initial.images.map(row => row.split(" ")[0]));
  const current = await images(docker);
  const entries = Map.groupBy(current, row => row.split(" ")[0]);
  for (const [id, records] of entries) {
    if (baselineIDs.has(id)) continue;
    const [image] = JSON.parse(await docker(["image", "inspect", id]));
    if (image.Config.Labels?.[ownerLabel] !== session.rebuild.owner) continue;
    assert.equal(image.Id, id);
    const tags = records.map(row => row.slice(id.length + 1)).filter(tag => tag !== "<none>:<none>");
    const expected = new Set([session.imagePrefix]);
    if (session.composeProject) expected.add(session.composeProject + "-app");
    assert.ok(tags.every(tag => expected.has(tag.replace(/^docker\.io\/library\//, "").split(":")[0])),
      "unexpected reference to the fixture-owned image " + id);
    for (const ref of new Set(tags.length ? tags : [id])) await docker(["image", "rm", ref]);
  }
  const final = await captureRebuildInventory(docker);
  assert.deepEqual(final, initial, "private Docker inventories and shared image references must return to baseline");
  return { at: new Date().toISOString(), inventory: final };
}

export async function checkRebuild(s, manifest, editorProcess) {
  const spec = s.rebuild;
  assert.equal(spec.base, s.composeProject ? composeBase : base);
  const docker = async args => (await execute(s.dockerWrapper, args, options)).stdout;
  const logPath = join(s.directory, "api-probe.jsonl");
  const readEvents = async () => {
    const data = await readFile(logPath, "utf8").catch(error => {
      if (error.code === "ENOENT") return "";
      throw error;
    });
    return data.split("\n").slice(0, -1).map(JSON.parse);
  };
  const waitFor = async event => {
    const deadline = Date.now() + 300_000;
    do {
      const events = await readEvents();
      const failure = events.find(entry => entry.event === "failed" || entry.event === "error");
      assert.ok(!failure, failure?.message);
      const found = events.filter(entry => entry.event === event);
      assert.ok(found.length <= 1, "duplicate editor event " + event);
      if (found.length) return found[0];
      await sleep(500);
    } while (Date.now() < deadline);
    throw Error("Timed out waiting for " + event + ". Inspect " + logPath + " and " + join(s.codeData, "logs"));
  };
  const verifySaved = async (entry, expected, value) => {
    const activated = (await readEvents()).find(e => e.event === "activation" && e.run === entry.run);
    assert.ok(activated && activated.remote === "dev-container" && activated.scheme === "vscode-remote"
      && activated.path === s.remoteWorkspace, "expected a matching activation in the remote workspace");
    assert.deepEqual([entry.file, entry.marker, entry.value, entry.saved, entry.dirty, entry.closed],
      [note, expected, value, true, false, false]);
    const ids = rows(await docker(["ps", "-q", "--no-trunc", "--filter", "label=devcontainer.local_folder=" + s.workspace]));
    assert.equal(ids.length, 1, "expected exactly one live fixture container");
    const [guest] = JSON.parse(await docker(["container", "inspect", ids[0]]));
    assert.equal(guest.Config.Labels["devcontainer.local_folder"], s.workspace);
    assert.equal(guest.State.Running, true);
    if (s.composeProject) {
      assert.deepEqual([guest.Config.Labels["com.docker.compose.project"], guest.Config.Labels["com.docker.compose.service"]],
        [s.composeProject, "app"]);
    }
    const mounts = guest.Mounts.filter(m => m.Destination === s.remoteWorkspace);
    assert.equal(mounts.length, 1, "expected exactly one workspace mount: " + JSON.stringify(guest.Mounts));
    const [mount] = mounts;
    assert.deepEqual([mount.Type, mount.RW], ["bind", true]);
    // Foundation can expose /private/tmp as /tmp. Verify the kernel directory identity on both spellings.
    const [sourcePath, workspacePath] = await Promise.all([realpath(mount.Source), realpath(s.workspace)]);
    assert.equal(sourcePath, workspacePath, "the bind source does not resolve to the synthetic workspace");
    const [sourceStat, workspaceStat] = await Promise.all([stat(mount.Source, { bigint: true }), stat(s.workspace, { bigint: true })]);
    assert.ok(sourceStat.isDirectory());
    assert.deepEqual([sourceStat.dev, sourceStat.ino], [workspaceStat.dev, workspaceStat.ino]);
    const [image] = JSON.parse(await docker(["image", "inspect", guest.Config.Image]));
    assert.equal(image.Config.Labels?.[ownerLabel], spec.owner);
    assert.match(image.Id, /^sha256:[a-f0-9]{64}$/);
    assert.match(guest.Image, /^sha256:[a-f0-9]{64}$/);
    const bootID = (await docker(["exec", guest.Id, "cat", "/proc/sys/kernel/random/boot_id"])).trim();
    assert.match(bootID, /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/);
    assert.equal(await docker(["exec", guest.Id, "cat", baked]), expected + "\n");
    assert.equal(await docker(["exec", guest.Id, "cat", s.remoteWorkspace + "/" + note]), value);
    assert.equal(await readFile(join(s.workspace, note), "utf8"), value);
    return { run: entry.run, container: guest.Id, image: image.Id, containerImage: guest.Image, tag: guest.Config.Image,
      bootID, startedAt: guest.State.StartedAt, marker: expected, note: value,
      mount: { source: mount.Source, destination: mount.Destination, resolved: sourcePath,
        device: sourceStat.dev.toString(), inode: sourceStat.ino.toString() } };
  };
  const first = await waitFor("rebuild-before");
  const original = "before:" + first.run + "\n";
  const client = await editorProcess();
  assert.ok(client, "expected an isolated VS Code window");
  spec.original = await verifySaved(first, spec.before, original);
  if (s.composeProject) {
    spec.original.database = await checkRebuildDatabase(docker, s.composeProject, spec.original.container, first.run, true);
    spec.original.hooks = await checkRebuildHooks(s.workspace, 1);
  }
  await writeFile(manifest, JSON.stringify(s, null, 2) + "\n");
  const path = join(s.workspace, s.composeProject ? "Dockerfile" : ".devcontainer/Dockerfile");
  assert.equal(await readFile(path, "utf8"), await dockerfile(spec.owner, spec.before, s.composeProject));
  await writeFile(path, await dockerfile(spec.owner, spec.after, s.composeProject));
  const challenge = randomUUID();
  const request = join(s.directory, "rebuild-request.json");
  await writeFile(request + ".new", JSON.stringify({ run: first.run, challenge }), { flag: "wx", mode: 0o600 });
  await rename(request + ".new", request);
  const command = await waitFor("rebuild-command");
  assert.deepEqual([command.run, command.challenge, command.command], [first.run, challenge, "remote-containers.rebuildContainer"]);
  const second = await waitFor("rebuild-after");
  assert.notEqual(second.run, first.run, "expected a fresh extension host activation after replacement");
  assert.deepEqual([second.firstRun, second.challenge, second.previous], [first.run, challenge, original]);
  spec.replacement = await verifySaved(second, spec.after, original + "after:" + challenge + "\n");
  if (s.composeProject) {
    const database = await checkRebuildDatabase(docker, s.composeProject, spec.replacement.container, first.run, false);
    assert.deepEqual(database.storage, spec.original.database.storage, "the rebuilt app must use the original database and named volume");
    spec.replacement.database = database;
    spec.replacement.hooks = await checkRebuildHooks(s.workspace, 2);
  }
  for (const key of ["container", "image", "containerImage", "bootID"]) {
    assert.notEqual(spec.original[key], spec.replacement[key], "rebuild preserved " + key);
  }
  const all = rows(await docker(["ps", "-aq", "--no-trunc", "--filter", "label=devcontainer.local_folder=" + s.workspace]));
  assert.deepEqual(all, [spec.replacement.container], "the old dev container must have been removed");
  assert.deepEqual(await editorProcess(), client, "the isolated VS Code app was replaced");
  assert.equal((await readEvents()).filter(e => e.event === "rebuild-command").length, 1);
  spec.command = { id: command.command, challenge, at: command.at, client };
  spec.verifiedAt = new Date().toISOString();
  await writeFile(manifest, JSON.stringify(s, null, 2) + "\n");
  console.log("devcontainers-editor-rebuild-ok", JSON.stringify({ original: spec.original, replacement: spec.replacement }));
}

export function editorEnvironment(source) {
  const env = Object.fromEntries(Object.entries(source).filter(([key]) =>
    ["HOME", "PATH", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "__CF_USER_TEXT_ENCODING", "DOCKAIR_IDE_MEMORY"].includes(key)
      || key.startsWith("LC_")));
  // Xcode test hosts can launch helpers with only the system utility directories in PATH.
  env.PATH = [...new Set([...(env.PATH ?? "").split(":").filter(Boolean), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])].join(":");
  env.GIT_CONFIG_GLOBAL = "/dev/null";
  env.GIT_CONFIG_NOSYSTEM = "1";
  env.DOCKAIR_DEFAULT_NETWORK_ANCHOR = "0";
  return env;
}

if (import.meta.main) {
  const flags = process.argv.slice(2);
  assert.ok(!flags.length || flags.length === 1 && flags[0] === "--compose", "usage: node examples/devcontainers/verify-ide-rebuild.mjs [--compose]");
  assert.equal(process.platform, "darwin");
  assert.ok(!process.env.DOCKAIR_INIT_IMAGE, "the rebuild verifier uses stock Apple Container");
  const env = editorEnvironment(process.env);
  const prepare = [join(example, "verify-ide.mjs"), "prepare", ...flags, "--rebuild"];
  const getManifest = output => /^Session: (\/private\/tmp\/dockair-ide-[a-zA-Z0-9]+\/session\.json)$/m.exec(output)?.[1];
  let result;
  try {
    result = await execute(process.execPath, prepare, { ...options, timeout: 200_000, env });
  } catch (error) {
    const manifest = getManifest(error.stdout ?? "");
    if (manifest) {
      console.error("Preparation failed, retained artifacts at " + manifest);
      await execute(process.execPath, [join(example, "verify-ide.mjs"), "cleanup", manifest], { ...options, timeout: 190_000, env });
    }
    throw error;
  }
  const manifest = getManifest(result.stdout);
  assert.ok(manifest, "prepared gateway did not return a private manifest");
  console.log("Editor Rebuild session: " + manifest);
  // The common API runner owns the isolated Code process and always executes the session cleanup.
  const run = await execute(process.execPath, [join(example, "verify-ide-api.mjs"), "run", manifest],
    { ...options, timeout: 1_250_000, env });
  process.stdout.write(run.stdout);
  const saved = JSON.parse(await readFile(manifest, "utf8"));
  assert.ok(saved.rebuild.verifiedAt && saved.rebuild.cleanup?.at);
  console.log("Editor Rebuild cleanup verified. Artifacts: " + saved.directory);
}
