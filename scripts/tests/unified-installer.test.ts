import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const repoRoot = resolve(import.meta.dir, "../..");
const bashPath = "/bin/bash";
let trueBinary: string;
const buildPkgScript = join(repoRoot, "scripts/release/build-pkg.sh");
const buildDesktopAppScript = join(repoRoot, "scripts/release/build-desktop-app.sh");
const restrictedEnv = { PATH: "/usr/bin:/bin" };

function runBuildPkg(version: string, output: string, app: string) {
  return spawnSync(
    bashPath,
    [buildPkgScript, "--binary", trueBinary, "--version", version, "--output", output, "--app", app],
    {
      cwd: repoRoot,
      env: restrictedEnv,
      encoding: "utf8",
    },
  );
}

function runBuildDesktopApp(version: string, app: string) {
  return spawnSync(bashPath, [buildDesktopAppScript, trueBinary, version, app], {
    cwd: repoRoot,
    env: restrictedEnv,
    encoding: "utf8",
  });
}

function withTempDir(fn: (dir: string) => void) {
  const dir = mkdtempSync(join(tmpdir(), "dockair-unified-installer-"));
  try {
    // macOS system executables can be arm64e-only on Apple Silicon.
    trueBinary = join(dir, "fixture");
    const build = spawnSync("/usr/bin/clang", ["-arch", "arm64", "-x", "c", "-", "-o", trueBinary], {
      env: restrictedEnv, input: "int main(void) { return 0; }",
    });
    expect(build.status).toBe(0);
    fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function expectRejectedDesktopApp(result: ReturnType<typeof runBuildPkg>, output: string) {
  expect(result.status).not.toBe(0);
  expect(result.stderr.toLowerCase()).toContain("desktop");
  expect(existsSync(output)).toBe(false);
}

if (process.platform !== "darwin") {
  test.skip("unified installer packaging (macOS only)", () => {});
} else {
  describe("unified installer packaging", () => {
    test("CLI-only package guards command and licenses without claiming Desktop or helpers", () => {
      withTempDir(dir => {
        // Exercise the real builder before CI has resolved any Swift dependencies.
        const scripts = join(dir, "scripts/release");
        mkdirSync(scripts, { recursive: true });
        for (const name of ["build-pkg.sh", "collect-notices.py", "preinstall"]) {
          copyFileSync(join(repoRoot, "scripts/release", name), join(scripts, name));
        }
        mkdirSync(join(dir, ".build/checkouts"), { recursive: true });
        mkdirSync(join(dir, "runtime/pod"), { recursive: true });
        for (const name of ["Package.resolved", "runtime/pod/Package.resolved"]) {
          writeFileSync(join(dir, name), JSON.stringify({ pins: [] }));
        }
        for (const name of ["LICENSE", "NOTICE"]) writeFileSync(join(dir, name), "fixture");
        const output = join(dir, "cli.pkg");
        const build = spawnSync(bashPath, [join(scripts, "build-pkg.sh"), "--binary", trueBinary,
          "--version", "0.27.0", "--output", output], { env: restrictedEnv });
        expect(build.status).toBe(0);
        const expanded = join(dir, "expanded");
        expect(spawnSync("/usr/sbin/pkgutil", ["--expand-full", output, expanded], { env: restrictedEnv }).status).toBe(0);
        const component = join(expanded, "component.pkg");
        expect(readFileSync(join(component, "PackageInfo"), "utf8")).toContain('<preinstall file="./preinstall"');
        const target = join(dir, "target");
        const preinstall = join(component, "Scripts/preinstall");
        const run = () => spawnSync(preinstall, [output, "/", target], { env: restrictedEnv, encoding: "utf8" });
        mkdirSync(join(target, "Applications/DockAir.app"), { recursive: true });
        mkdirSync(join(target, "usr/local/libexec/dockair-pod"), { recursive: true });
        expect(run().status).toBe(0);
        const docs = join(target, "usr/local/share/doc/dockair");
        mkdirSync(docs, { recursive: true });
        symlinkSync(join(dir, "missing"), join(docs, "licenses"));
        const linked = run();
        expect(linked.status).toBe(1);
        expect(linked.stderr).toContain("licenses");
        rmSync(join(docs, "licenses"));
        mkdirSync(join(target, "usr/local/bin"), { recursive: true });
        writeFileSync(join(target, "usr/local/bin/dockair"), "unmanaged");
        const conflict = run();
        expect(conflict.status).toBe(1);
        expect(conflict.stderr).toContain("usr/local/bin/dockair");
      });
    });

    test("preflight accepts a clean target and refuses existing or linked paths", () => {
      withTempDir(dir => {
        const run = () => spawnSync(bashPath, [join(repoRoot, "scripts/release/preinstall"), "fixture.pkg", "/", dir], { env: restrictedEnv });
        expect(run().status).toBe(0);
        mkdirSync(join(dir, "Applications/DockAir.app"), { recursive: true });
        expect(run().status).not.toBe(0);
        mkdirSync(join(dir, "usr/local/bin"), { recursive: true });
        writeFileSync(join(dir, "usr/local/bin/dockair"), "fixture");
        expect(run().stderr.toString()).toContain("usr/local/bin/dockair");
      });
      withTempDir(dir => {
        symlinkSync(join(dir, "missing"), join(dir, "Applications"));
        const result = spawnSync(bashPath, [join(repoRoot, "scripts/release/preinstall"), "fixture.pkg", "/", dir], { env: restrictedEnv });
        expect(result.status).not.toBe(0);
      });
    });

    test("preflight rejects linked license destinations", () => {
      withTempDir(dir => {
        const docs = join(dir, "usr/local/share/doc/dockair");
        mkdirSync(docs, { recursive: true });
        symlinkSync(join(dir, "elsewhere"), join(docs, "licenses"));
        const result = spawnSync(bashPath, [join(repoRoot, "scripts/release/preinstall"), "fixture.pkg", "/", dir], { env: restrictedEnv });
        expect(result.status).not.toBe(0);
        expect(result.stderr.toString()).toContain("licenses");
      });
    });

    test("rejects a missing desktop app before notice collection", () => {
      withTempDir((dir) => {
        const output = join(dir, "fixture.pkg");
        const app = join(dir, "DockAir.app");
        const result = runBuildPkg("0.27.0", output, app);
        expectRejectedDesktopApp(result, output);
      });
    });

    test("rejects a symlinked desktop app before notice collection", () => {
      withTempDir((dir) => {
        const output = join(dir, "fixture.pkg");
        const target = join(dir, "target.app");
        const app = join(dir, "DockAir.app");
        mkdirSync(target);
        symlinkSync(target, app);

        const result = runBuildPkg("0.27.0", output, app);
        expectRejectedDesktopApp(result, output);
      });
    });

    test("rejects a wrong-version desktop app before notice collection", () => {
      withTempDir((dir) => {
        const output = join(dir, "fixture.pkg");
        const app = join(dir, "DockAir.app");
        const fixture = runBuildDesktopApp("0.26.0", app);
        expect(fixture.status).toBe(0);

        const result = runBuildPkg("0.27.0", output, app);
        expectRejectedDesktopApp(result, output);
      });
    });
  });
}
