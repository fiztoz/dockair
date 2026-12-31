import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const repoRoot = resolve(import.meta.dir, "../..");
const pathEnv = { PATH: process.env.PATH ?? "/usr/bin:/bin" };
const developerIdFlag = "--developer-id";

function runBuild(args: string[]) {
  return spawnSync("bash", ["scripts/release/build-desktop-app.sh", ...args], {
    cwd: repoRoot,
    env: pathEnv,
    encoding: "utf8",
  });
}

function withTempDir(fn: (dir: string) => void) {
  const dir = mkdtempSync(join(tmpdir(), "dockair-desktop-app-"));
  try {
    fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function plistValue(plist: string, key: string) {
  const result = spawnSync("plutil", ["-extract", key, "raw", plist], { encoding: "utf8" });
  expect(result.status).toBe(0);
  return result.stdout.trim();
}

if (process.platform !== "darwin") {
  test.skip("desktop app packaging (macOS only)", () => {});
} else {
  describe("desktop app packaging", () => {
    test("builds a signed app bundle with expected metadata", () => {
      withTempDir((dir) => {
        const out = join(dir, "DockAir.app");
        const result = runBuild(["/usr/bin/true", "1.2.3", out]);
        expect(result.status).toBe(0);

        expect(existsSync(join(out, "Contents/MacOS/DockAir"))).toBe(true);
        const plist = join(out, "Contents/Info.plist");
        expect(plistValue(plist, "CFBundleIdentifier")).toBe("io.dockair.desktop");
        expect(plistValue(plist, "CFBundleShortVersionString")).toBe("1.2.3");

        const verify = spawnSync("codesign", ["--verify", "--strict", out], { encoding: "utf8" });
        expect(verify.status).toBe(0);
      });
    });

    test("rejects an invalid version", () => {
      withTempDir((dir) => {
        const out = join(dir, "DockAir.app");
        const result = runBuild(["/usr/bin/true", "not-a-version", out]);
        expect(result.status).not.toBe(0);
      });
    });

    test("rejects --developer-id without identity variables", () => {
      withTempDir((dir) => {
        const out = join(dir, "DockAir.app");
        const result = runBuild(["/usr/bin/true", "1.2.3", out, developerIdFlag]);
        expect(result.status).not.toBe(0);
      });
    });

    test("never overwrites an existing output", () => {
      withTempDir((dir) => {
        const out = join(dir, "DockAir.app");
        mkdirSync(out);
        const sentinel = join(out, "sentinel");
        writeFileSync(sentinel, "keep");

        const result = runBuild(["/usr/bin/true", "1.2.3", out]);
        expect(result.status).not.toBe(0);
        expect(readFileSync(sentinel, "utf8")).toBe("keep");
      });
    });
  });
}
