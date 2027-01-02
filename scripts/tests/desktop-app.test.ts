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
        const metadata = spawnSync("plutil", ["-convert", "json", "-o", "-", plist], { encoding: "utf8" });
        expect(metadata.status).toBe(0);
        const info = JSON.parse(metadata.stdout);
        expect(info.CFBundleIdentifier).toBe("io.dockair.desktop");
        expect(info.CFBundleShortVersionString).toBe("1.2.3");
        // An exec launcher broke menu-bar registration on macOS 27.3.1. Fixture paths are test-only.
        expect(info.CFBundleExecutable).toBe("DockAir");
        expect(info).not.toHaveProperty("LSEnvironment");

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
