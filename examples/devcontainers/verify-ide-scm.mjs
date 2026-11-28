import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";

const execute = promisify(execFile);

export async function prepareSourceControl(workspace) {
  const file = "scm-proof.txt";
  const baseline = "original:" + randomUUID() + "\n";
  const git = async args => (await execute("/usr/bin/git", ["-C", workspace, ...args], {
    env: { PATH: "/usr/bin:/bin", GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" },
  })).stdout;
  await mkdir(join(workspace, ".git"), { mode: 0o700 });
  await git(["init", "--template=", "--initial-branch=main", "."]);
  await mkdir(join(workspace, ".git/info"), { recursive: true });
  // Keep the Compose checkout and editor's other probes out of Stage All.
  await writeFile(join(workspace, ".git/info/exclude"), "*\n");
  await writeFile(join(workspace, file), baseline, { flag: "wx" });
  await git(["add", "--force", "--", file]);
  await git(["-c", "user.name=DockAir fixture", "-c", "user.email=fixture@invalid.example",
    "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-m", "Source Control baseline"]);
  return { file, baseline, head: (await git(["rev-parse", "HEAD"])).trim() };
}

// These read-only commands run independently of Code's Git extension.
export async function checkSourceControl(scm, phase, content, git, readHost, readGuest) {
  assert.ok(phase === "staged" || phase === "unstaged");
  assert.notEqual(content, scm.baseline);
  const tracked = await git(["ls-files"]);
  assert.equal(tracked, scm.file + "\n", "fixture must contain exactly one tracked path");
  const head = (await git(["rev-parse", "HEAD"])).trim();
  assert.equal(head, scm.head);
  assert.equal(await git(["show", "HEAD:" + scm.file]), scm.baseline);
  const index = await git(["show", ":" + scm.file]);
  assert.equal(index, phase === "staged" ? content : scm.baseline);
  assert.equal(await readHost(), content);
  assert.equal(await readGuest(), content);
  const status = await git(["status", "--porcelain=v1"]);
  assert.equal(status, (phase === "staged" ? "M  " : " M ") + scm.file + "\n");
  return { phase, head, status: status.trimEnd(), index, workingTree: content };
}
