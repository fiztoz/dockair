import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

function fixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "dockair-desktop-")));
  const cli = join(root, "fixture.ts");
  mkdirSync(join(root, "data"));
  copyFileSync(join(import.meta.dir, "fixtures/desktop-inventory.ts"), cli);
  const host = "unix://" + join(root, "data/docker.sock");
  function run(...args: string[]) {
    return spawnSync(process.execPath, [cli, ...args], { cwd: root, encoding: "utf8", env: { HOME: root } });
  }
  return { root, host, run, [Symbol.dispose]() { rmSync(root, { recursive: true, force: true }); } };
}

test("Desktop keyboard fixture serves distinct inventory and Compose results without a socket", () => {
  using f = fixture();
  function list(...args: string[]) {
    const result = f.run("--host", f.host, ...args);
    expect(result.status).toBe(0);
    return result.stdout.trim().split("\n").map(line => JSON.parse(line));
  }
  const rows = list("ps", "--all", "--no-trunc", "--format", "json");
  expect(rows.map(row => row.Image)).toEqual(["nginx:alpine", "redis:7"]);
  const project = list("ps", "--all", "--no-trunc", "--filter", "label=com.docker.compose.project", "--format", "{}");
  expect(project.map(row => row.ID)).toEqual(rows.map(row => row.ID));
  expect(project.map(row => row.Service)).toEqual(["web", "cache"]);
  for (const row of project) expect(row.Hash).toMatch(/^[a-f0-9]{64}$/);
  expect(list("network", "ls", "--no-trunc", "--format", "{{json .}}")[0].Name).toBe("store-network");
  expect(list("volume", "ls", "--format", "{{json .}}")[0].Name).toBe("store-data");
  expect(list("image", "ls", "--no-trunc", "--format", "{{json .}}")[0].Tag).toBe("alpine");
  expect(readdirSync(join(f.root, "data"))).toEqual([]);
});

test("Desktop keyboard fixture refuses foreign endpoints, exec, mutations and unexpected arguments", () => {
  using f = fixture();
  const ps = ["ps", "--all", "--no-trunc", "--format", "json"];
  expect(f.run(...ps).status).toBe(98);
  expect(f.run("--host", "unix:///var/run/docker.sock", ...ps).status).toBe(98);
  const id = "a".repeat(64);
  for (const args of [[...ps, "--host", f.host], ["exec", "-it", id, "/bin/sh"], ["stop", id],
    ["start", id], ["rm", id], ["volume", "rm", "store-data"], ["logs", "--tail", "200", "unknown"]]) {
    const result = f.run("--host", f.host, ...args);
    expect(result.status).toBe(99);
    expect(result.stdout).toBe("");
    expect(result.stderr).not.toContain(id);
  }
});
