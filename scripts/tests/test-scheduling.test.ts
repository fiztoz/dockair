import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { resolve } from "node:path";

const width = "--experimental-maximum-parallelization-width";

function testCommand(target: string, flags: string, supported = true) {
  // A stub advertises only the requested SwiftPM capabilities. Never run a nested test suite.
  const swift = supported ? "echo " + width : "echo swift";
  const result = spawnSync("make", ["-n", target, "SWIFT=" + swift, "JOBS=2", "SWIFT_TEST_FLAGS=" + flags], {
    cwd: resolve(import.meta.dir, "../.."), encoding: "utf8",
    env: { PATH: "/usr/bin:/bin", DEVELOPER_DIR: process.env.DEVELOPER_DIR },
  });
  expect(result.status, result.stderr).toBe(0);
  return result.stdout.split("\n").find(line => line.startsWith(swift + " test -j "))?.slice(swift.length).trim();
}

test("local Swift test width is independent of build jobs and additive flags", () => {
  for (const target of ["test", "check"]) {
    expect(testCommand(target, "--disable-automatic-resolution")).toContain(width + " 8");
    expect(testCommand(target, "--disable-automatic-resolution")).toContain("--disable-automatic-resolution");
    expect(testCommand(target, "", false)).toContain("--no-parallel");
  }
});

test("explicit test scheduling overrides the default exactly once", () => {
  for (const flags of ["--no-parallel", "--parallel", width + " 4", width + "=3"]) {
    expect(testCommand("check", flags)?.split(/\s+/)).toEqual(["test", "-j", "2", ...flags.split(" ")]);
  }
});
