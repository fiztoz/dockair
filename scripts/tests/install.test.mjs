import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmod, copyFile, link, mkdir, mkdtemp, readFile, readdir, readlink, realpath, rm, stat, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { test } from "./test-harness.mjs";

const execute = promisify(execFile);
const installer = fileURLToPath(new URL("../../install.sh", import.meta.url));
const setupHelper = fileURLToPath(new URL("../install-setup.sh", import.meta.url));

// Tools install.sh shells out to besides the mocked host/build commands.
const REAL_TOOLS = ["cat", "chmod", "cmp", "find", "ln", "mkdir", "mktemp", "mv", "readlink", "rm", "rmdir", "sed", "shasum"];

function realToolPath(name) {
  return execFileSync("/bin/sh", ["-c", `command -v ${name}`], { encoding: "utf8" }).trim();
}

function sha256hex(data) {
  return createHash("sha256").update(data).digest("hex");
}

const MOCK_ID = `#!/bin/sh
if [ "$1" = "-u" ]; then echo "\${MOCK_UID:-501}"; exit 0; fi
echo "mock id: unexpected arguments: $*" >&2
exit 64
`;

const MOCK_UNAME = `#!/bin/sh
case "$1" in
  -s) echo "\${MOCK_UNAME_S:-Darwin}" ;;
  -m) echo "\${MOCK_UNAME_M:-arm64}" ;;
  *) echo "mock uname: unexpected arguments: $*" >&2
     exit 64 ;;
esac
`;

const MOCK_SW_VERS = `#!/bin/sh
if [ "$1" = "-productVersion" ]; then echo "\${MOCK_MACOS_VERSION:-26.3}"; exit 0; fi
echo "mock sw_vers: unexpected arguments: $*" >&2
exit 64
`;

const MOCK_XCRUN = `#!/bin/sh
printf 'swift-driver version: 1.127.4 Apple Swift version 6.2 (swiftlang-6.2)\\nTarget: arm64-apple-macosx26.0\\n'
`;

const MOCK_MAKE = `#!/bin/sh
if [ "\${MOCK_MAKE_FAIL:-}" = "1" ]; then
  echo "mock make: simulated build failure" >&2
  exit 1
fi
if [ "$1" != "build" ]; then
  echo "mock make: unexpected target: $*" >&2
  exit 64
fi
mkdir -p bin
cp "$MOCK_MAKE_SOURCE" bin/dockair
chmod 755 bin/dockair
`;

const MOCK_MAKE_EXPLODES = `#!/bin/sh
echo "mock make: the build must not be invoked for a prebuilt install" >&2
exit 97
`;

// cp wrapper: the installer must survive a staged copy failing mid-install.
const MOCK_CP = `#!/bin/sh
if [ "\${MOCK_CP_FAIL:-}" = "1" ]; then
  echo "mock cp: simulated staging copy failure" >&2
  exit 1
fi
exec "${realToolPath("cp")}" "$@"
`;

// mktemp wrapper: fail one chosen call so tests can interrupt the installer
// between the payload commit and the receipt write (calls: 1 stages the
// payload, 2 stages the receipt, later calls stage symlink switches).
const MOCK_MKTEMP = `#!/bin/sh
n=0
if [ -f "$MOCK_MKTEMP_STATE" ]; then n=$(cat "$MOCK_MKTEMP_STATE"); fi
n=$((n + 1))
printf '%s\\n' "$n" > "$MOCK_MKTEMP_STATE"
if [ -n "\${MOCK_MKTEMP_FAIL_AT:-}" ] && [ "$n" -eq "$MOCK_MKTEMP_FAIL_AT" ]; then
  echo "mock mktemp: simulated failure on call $n" >&2
  exit 1
fi
exec "${realToolPath("mktemp")}" "$@"
`;

// Isolated fixture: a temp repo holding a copy of install.sh, a sandbox bin
// directory that shadows every command install.sh runs (mocked host/build
// commands plus symlinks to the real file tools), and a private HOME. Nothing
// here can reach the user's real ~/.local, sudo, Docker or any service.
async function fixture(t, options = {}) {
  // realpath: macOS tmpdir() lives under /var, a symlink to /private/var; the
  // installer resolves prefixes physically, so the fixture must too.
  const root = await realpath(await mkdtemp(join(tmpdir(), "dockair-install-")));
  t.after(() => rm(root, { recursive: true, force: true }));
  const spaced = options.spaces === true;
  const home = join(root, spaced ? "home dir" : "home");
  const repo = join(root, spaced ? "repo copy" : "repo");
  const mockbin = join(root, "mockbin");
  const workdir = join(root, "elsewhere");
  await Promise.all([
    mkdir(home, { recursive: true }),
    mkdir(repo, { recursive: true }),
    mkdir(mockbin, { recursive: true }),
    mkdir(workdir, { recursive: true }),
  ]);
  await copyFile(installer, join(repo, "install.sh"));
  await mkdir(join(repo, "scripts"));
  await copyFile(setupHelper, join(repo, "scripts/install-setup.sh"));
  await chmod(join(repo, "install.sh"), 0o755);
  await writeFile(join(repo, "Makefile"), "# fixture: install.sh only needs this file to exist\n");

  const mocks = {
    id: MOCK_ID,
    uname: MOCK_UNAME,
    "sw_vers": MOCK_SW_VERS,
    cp: MOCK_CP,
    mktemp: options.mktempMock ? MOCK_MKTEMP : null,
    make: options.make === false ? null : (options.explodingMake ? MOCK_MAKE_EXPLODES : MOCK_MAKE),
    xcrun: options.xcrun === false ? null : MOCK_XCRUN,
  };
  for (const [name, body] of Object.entries(mocks)) {
    if (body === null) continue;
    const path = join(mockbin, name);
    await writeFile(path, body);
    await chmod(path, 0o755);
  }
  for (const tool of REAL_TOOLS) {
    if (tool === "shasum" && options.shasum === false) continue;
    if (tool === "mktemp" && options.mktempMock) continue;
    await symlink(realToolPath(tool), join(mockbin, tool));
  }

  // Fixture "build output" / prebuilt binary; its content defines the install
  // identity (sha256) so tests can simulate upgrades by swapping it.
  const binarySource = join(root, spaced ? "pre built binary" : "prebuilt-binary");
  let binaryLabel = "v1";
  const writeBinary = async (label = binaryLabel) => {
    binaryLabel = label;
    await writeFile(binarySource, `#!/bin/sh\necho "dockair fixture ${label} $*"\n`);
    await chmod(binarySource, 0o755);
    return binarySource;
  };
  await writeBinary();

  const prefix = options.prefix ?? join(home, spaced ? ".local dir" : ".local");
  const env = {
    ...process.env,
    PATH: mockbin,
    HOME: home,
    MOCK_MAKE_SOURCE: binarySource,
    MOCK_MKTEMP_STATE: join(root, "mktemp-call-count"),
    ...(options.env ?? {}),
  };
  const run = (args, overrides = {}) => execute("/bin/bash", [join(repo, "install.sh"), ...args], {
    cwd: workdir,
    env: { ...env, ...(overrides.env ?? {}) },
    timeout: 10000,
  });

  return { root, home, repo, mockbin, workdir, prefix, binarySource, writeBinary, env, run };
}

function linkPath(prefix) {
  return join(prefix, "bin", "dockair");
}

function libexecRoot(prefix) {
  return join(prefix, "libexec", "dockair");
}

function receiptPath(prefix) {
  return join(libexecRoot(prefix), "receipt");
}

function currentPath(prefix) {
  return join(libexecRoot(prefix), "current");
}

function payloadPath(prefix, sha) {
  return join(libexecRoot(prefix), sha, "dockair");
}

function markerPath(prefix, sha) {
  return join(libexecRoot(prefix), sha, "marker");
}

function lockPath(prefix) {
  return join(prefix, "libexec", "dockair.lock");
}

// The full owned state: stable link, current pointer, exact payload+marker,
// exact receipt. prev is the receipt's explicitly recorded predecessor.
async function assertInstalled(prefix, sourcePath, prev = "") {
  const data = await readFile(sourcePath);
  const sha = sha256hex(data);
  assert.equal(await readlink(linkPath(prefix)), "../libexec/dockair/current/dockair");
  assert.equal(await readlink(currentPath(prefix)), sha);
  assert.equal(await readFile(payloadPath(prefix, sha), "utf8"), data.toString());
  assert.equal((await stat(payloadPath(prefix, sha))).mode & 0o777, 0o755);
  assert.equal(await readFile(markerPath(prefix, sha), "utf8"), `dockair-version v1\nsha256=${sha}\n`);
  assert.equal(await readFile(receiptPath(prefix), "utf8"), `dockair-install-receipt v2\nsha256=${sha}\nprevious=${prev}\n`);
  return sha;
}

async function assertNotInstalled(prefix) {
  await assert.rejects(readlink(linkPath(prefix)), /ENOENT/);
  await assert.rejects(readFile(receiptPath(prefix)), /ENOENT/);
  await assert.rejects(readlink(currentPath(prefix)), /ENOENT/);
}

// Snapshot of everything the installer owns, for "nothing changed" checks.
async function ownedState(prefix, sha) {
  return {
    link: await readlink(linkPath(prefix)),
    current: await readlink(currentPath(prefix)),
    receipt: await readFile(receiptPath(prefix), "utf8"),
    payload: await readFile(payloadPath(prefix, sha), "utf8"),
    mode: (await stat(payloadPath(prefix, sha))).mode & 0o777,
    entries: (await readdir(libexecRoot(prefix))).sort(),
  };
}

// The emitted PATH guidance must be exactly one copy-pastable shell-safe line.
async function assertPathGuidance(stdout, prefix) {
  const lines = stdout.split("\n");
  const exportLine = lines.find(line => line.startsWith("  export PATH="));
  assert.ok(exportLine, `missing export PATH line in:\n${stdout}`);
  // Apostrophes need the POSIX '\'' escape inside single quotes; any other
  // path must not rely on backslash escapes at all.
  assert.ok(!exportLine.includes("\\") || prefix.includes("'"), `PATH line must not need backslash escapes: ${exportLine}`);
  const probe = await execute("/bin/sh", ["-c", `${exportLine}\ncommand -v dockair`], { timeout: 5000 });
  assert.equal(probe.stdout.trim(), linkPath(prefix));
  return exportLine;
}

test("--help and -h describe every option without side effects", async t => {
  const f = await fixture(t);
  for (const flag of ["--help", "-h"]) {
    const result = await f.run([flag]);
    assert.equal(result.stderr, "");
    assert.match(result.stdout, /Usage: \.\/install\.sh/);
    for (const option of ["--prefix", "--binary", "--with-pod", "--uninstall", "--help", "--check", "--interactive", "--terminal", "--non-interactive"]) {
      assert.ok(result.stdout.includes(option), `help must document ${option}`);
    }
    assert.match(result.stdout, /each require their own confirmation/);
    assert.match(result.stdout, /Upgrade:/);
    await assertNotInstalled(f.prefix);
    await assert.rejects(readFile(join(f.home, ".local")), /ENOENT/);
  }
});

test("invalid arguments fail with usage hints and install nothing", async t => {
  const f = await fixture(t);
  const cases = [
    [["--bogus"], /unknown option: --bogus/],
    [["stray"], /unexpected argument: stray/],
    [["--prefix"], /--prefix requires a PATH/],
    [["--prefix="], /--prefix requires a PATH/],
    [["--binary"], /--binary requires a PATH/],
    [["--binary", f.binarySource, "--uninstall"], /--binary cannot be combined with --uninstall/],
    [["--with-pod", "--uninstall"], /--with-pod cannot be combined with --uninstall/],
  ];
  for (const [args, message] of cases) {
    await assert.rejects(f.run(args), error => {
      assert.equal(error.code, 2);
      assert.match(error.stderr, message);
      assert.match(error.stderr, /Try '\.\/install\.sh --help'\./);
      return true;
    });
    await assertNotInstalled(f.prefix);
  }
});

test("the installer refuses to run as root", async t => {
  const f = await fixture(t);
  await assert.rejects(f.run(["--prefix", f.prefix], { env: { MOCK_UID: "0" } }), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /refusing to run as root/);
    assert.match(error.stderr, /never needs sudo/);
    return true;
  });
  await assert.rejects(readFile(join(f.home, ".local")), /ENOENT/);
});

test("unsupported hosts are rejected before any install work", async t => {
  const f = await fixture(t);
  const cases = [
    [{ MOCK_UNAME_S: "Linux" }, /unsupported host 'Linux'/],
    [{ MOCK_UNAME_M: "x86_64" }, /unsupported host architecture 'x86_64'/],
    [{ MOCK_MACOS_VERSION: "25.6" }, /unsupported macOS version '25\.6'/],
    [{ MOCK_MACOS_VERSION: "nonsense" }, /cannot parse the macOS version/],
  ];
  for (const [env, message] of cases) {
    await assert.rejects(f.run(["--prefix", f.prefix], { env }), error => {
      assert.equal(error.code, 1);
      assert.match(error.stderr, message);
      assert.match(error.stderr, /macOS 26 or newer/);
      return true;
    });
    await assert.rejects(readFile(join(f.home, ".local")), /ENOENT/);
    await assertNotInstalled(f.prefix);
  }
});

test("source install builds with make and installs a linked, receipted binary", async t => {
  const f = await fixture(t);
  const result = await f.run([]);
  assert.equal(result.stderr, "");
  assert.match(result.stdout, /Building DockAir \(make build\)/);
  const sha = await assertInstalled(f.prefix, f.binarySource);
  // The repo copy's bin/dockair is the build output the installer consumed.
  assert.equal(sha256hex(await readFile(join(f.repo, "bin", "dockair"))), sha);
  await assertPathGuidance(result.stdout, f.prefix);
  assert.match(result.stdout, /dockair doctor/);
  // Installed binary runs from any cwd once PATH is set.
  const exportLine = result.stdout.split("\n").find(line => line.startsWith("  export PATH="));
  const run = await execute("/bin/sh", ["-c", `${exportLine}\ndockair hello`], { cwd: f.workdir, timeout: 5000 });
  assert.equal(run.stdout.trim(), "dockair fixture v1 hello");
});

test("prebuilt install works without make or xcrun and never invokes the build", async t => {
  const f = await fixture(t, { explodingMake: true });
  const result = await f.run(["--binary", f.binarySource]);
  assert.equal(result.stderr, "");
  assert.ok(!result.stdout.includes("Building"), "prebuilt install must not build");
  await assertInstalled(f.prefix, f.binarySource);
  await assertPathGuidance(result.stdout, f.prefix);

  // With no Xcode toolchain on PATH at all, prebuilt install still succeeds.
  const bare = await fixture(t, { make: false, xcrun: false });
  const bareResult = await bare.run(["--prefix", bare.prefix, "--binary", bare.binarySource]);
  assert.equal(bareResult.stderr, "");
  await assertInstalled(bare.prefix, bare.binarySource);
});

const podFiles = [
  "Package.resolved", "PodSupervisor", "engine_follower.py", "engine_images.py", "host.py",
  "loop-manager", "packaged_assets.py", "pod_inventory.py", "project-dns", "project_network.py",
  "replace_provider.py", "stream_exec.py", "verify.py",
];
const podBinaries = new Set(["PodSupervisor", "loop-manager", "project-dns"]);

async function writePod(dir, binary, revision = "v1") {
  await mkdir(dir, { recursive: true });
  let manifest = "";
  for (const name of podFiles) {
    const content = `fixture ${name} ${name === "host.py" ? revision : "v1"}\n`;
    await writeFile(join(dir, name), content, { mode: podBinaries.has(name) ? 0o755 : 0o644 });
    manifest += `${sha256hex(content)}  ${name}\n`;
  }
  await writeFile(join(dir, "SHA256SUMS"), manifest);
  const binarySha = sha256hex(await readFile(binary));
  return sha256hex(`dockair-version v2\nbinary=${binarySha}\npod=${sha256hex(manifest)}\n`);
}

test("opting in, replacing just a pod helper, and returning to stock switch complete versions", async t => {
  const f = await fixture(t, { spaces: true, make: false, xcrun: false });
  const args = ["--prefix", f.prefix, "--binary", f.binarySource];
  const prebuilt = join(f.root, "dockair-pod");
  const first = await writePod(prebuilt, f.binarySource);
  await f.run(args);
  const stock = await assertInstalled(f.prefix, f.binarySource);
  const root = libexecRoot(f.prefix);
  await assert.rejects(stat(join(root, stock, "dockair-pod")), /ENOENT/);

  await f.run([...args, "--with-pod"]);
  assert.equal(await readlink(currentPath(f.prefix)), first);
  assert.equal(await readFile(markerPath(f.prefix, first), "utf8"), `dockair-version v2\nsha256=${first}\n`);
  assert.equal(await readFile(receiptPath(f.prefix), "utf8"), `dockair-install-receipt v2\nsha256=${first}\nprevious=${stock}\n`);
  const installed = join(root, first, "dockair-pod");
  assert.deepEqual((await readdir(installed)).sort(), [...podFiles, "SHA256SUMS"].sort());
  for (const name of [...podFiles, "SHA256SUMS"]) {
    assert.deepEqual(await readFile(join(installed, name)), await readFile(join(prebuilt, name)));
    assert.equal((await stat(join(installed, name))).mode & 0o777, podBinaries.has(name) ? 0o755 : 0o644);
  }
  await assert.rejects(stat(join(root, stock)), /ENOENT/);
  const second = await writePod(prebuilt, f.binarySource, "v2");
  await f.run([...args, "--with-pod"]);
  assert.notEqual(first, second);
  assert.equal(await readlink(currentPath(f.prefix)), second);
  await assert.rejects(stat(join(root, first)), /ENOENT/);
  await f.run(args);
  await assertInstalled(f.prefix, f.binarySource, second);
  await assert.rejects(stat(join(root, second)), /ENOENT/);
  await f.run(["--prefix", f.prefix, "--uninstall"]);
  await assertNotInstalled(f.prefix);
});

test("--with-pod --check validates the prebuilt inventory before any prompts or prefix writes", async t => {
  const f = await fixture(t);
  const env = await setupMocks(f, { answer: "Yes" });
  const pod = join(f.repo, "bin/dockair-pod");
  const args = ["--check", "--with-pod", "--interactive"];
  const refusal = async (message = /invalid pod bundle/) => {
    await assert.rejects(f.run(args, { env }), error => {
      assert.match(error.stderr, message);
      return true;
    });
    for (const path of [f.prefix, env.SETUP_ACTIONS, env.SETUP_PROMPTS]) await assert.rejects(stat(path), /ENOENT/);
  };
  await refusal(/missing pod bundle/);
  await writePod(pod, f.binarySource);
  assert.match((await f.run(args, { env })).stdout, /Pod bundle: Ready/);
  await writeFile(join(pod, ".extra"), "mine");
  await refusal();
  await rm(join(pod, ".extra"));
  await writeFile(join(pod, "host.py"), "changed");
  await refusal();
  await writePod(pod, f.binarySource);
  const manifest = await readFile(join(pod, "SHA256SUMS"));
  await writeFile(join(pod, "SHA256SUMS"), Buffer.concat([manifest, Buffer.from("an unexpected entry\n")]));
  await refusal();
  await writeFile(join(pod, "SHA256SUMS"), manifest);
  const foreign = join(f.root, "outside.py");
  await copyFile(join(pod, "host.py"), foreign);
  await rm(join(pod, "host.py"));
  await symlink(foreign, join(pod, "host.py"));
  await refusal();
  await rm(join(pod, "host.py"));
  await link(foreign, join(pod, "host.py"));
  await refusal();
  await rm(join(pod, "host.py"));
  await copyFile(foreign, join(pod, "host.py"));
  await chmod(join(pod, "host.py"), 0o664);
  await refusal();
  await chmod(join(pod, "host.py"), 0o644);
  await f.run(["--with-pod", "--non-interactive"]);
  assert.equal((await stat(join(libexecRoot(f.prefix), "current/dockair-pod/host.py"))).isFile(), true);
});

test("bundled install interrupted before its receipt is reusable; uninstall removes only an exact bundle", async t => {
  const f = await fixture(t, { mktempMock: true });
  const pod = join(f.root, "dockair-pod");
  const sha = await writePod(pod, f.binarySource);
  const args = ["--binary", f.binarySource, "--with-pod"];
  await assert.rejects(f.run(args, { env: { MOCK_MKTEMP_FAIL_AT: "2" } }), /cannot stage the receipt/);
  assert.deepEqual(await readdir(libexecRoot(f.prefix)), [sha]);
  await assertNotInstalled(f.prefix);
  await f.run(args);
  assert.equal(await readlink(currentPath(f.prefix)), sha);
  await f.run(["--uninstall"]);
  await assert.rejects(stat(libexecRoot(f.prefix)), /ENOENT/);

  // Even a self-consistent substituted manifest cannot grant permission to
  // delete different content under the recorded old identity.
  await f.run(args);
  const installed = join(libexecRoot(f.prefix), sha, "dockair-pod");
  await writePod(installed, f.binarySource, "different");
  await assert.rejects(f.run(args), /exists but is not a version directory written by this installer/);
  assert.match((await f.run(["--uninstall"])).stderr, /warning: leaving/);
  assert.equal(await readFile(join(installed, "host.py"), "utf8"), "fixture host.py different\n");
  assert.equal((await readdir(installed)).length, podFiles.length + 1);
});

test("missing build prerequisites produce actionable messages", async t => {
  const noMake = await fixture(t, { make: false });
  await assert.rejects(noMake.run([]), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /'make' was not found on PATH/);
    assert.match(error.stderr, /--binary PATH/);
    return true;
  });
  await assertNotInstalled(noMake.prefix);

  const noXcrun = await fixture(t, { xcrun: false });
  await assert.rejects(noXcrun.run([]), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /'xcrun' was not found on PATH/);
    assert.match(error.stderr, /--binary PATH/);
    return true;
  });
  await assertNotInstalled(noXcrun.prefix);

  // shasum is required even for a prebuilt install: it verifies the payload.
  const noShasum = await fixture(t, { shasum: false });
  await assert.rejects(noShasum.run(["--binary", noShasum.binarySource]), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /'shasum' was not found on PATH/);
    return true;
  });
  await assertNotInstalled(noShasum.prefix);
});

test("install, update and PATH guidance handle paths with spaces", async t => {
  const f = await fixture(t, { spaces: true });
  assert.ok(f.prefix.includes(" "), "fixture prefix must contain spaces");
  assert.ok(f.binarySource.includes(" "), "fixture binary path must contain spaces");
  const result = await f.run(["--prefix", f.prefix, "--binary", f.binarySource]);
  const sha = await assertInstalled(f.prefix, f.binarySource);
  assert.ok(payloadPath(f.prefix, sha).includes(" "));
  const exportLine = await assertPathGuidance(result.stdout, f.prefix);
  const run = await execute("/bin/sh", ["-c", `${exportLine}\ndockair spaced`], { cwd: f.workdir, timeout: 5000 });
  assert.equal(run.stdout.trim(), "dockair fixture v1 spaced");
});

test("upgrades switch current atomically and clean only the recorded version", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);

  // Identical re-install: still one owned payload, nothing broken.
  await f.run(["--binary", f.binarySource]);
  await assertInstalled(f.prefix, f.binarySource);

  // Upgrade to new binary content: current and receipt move to the new sha,
  // the explicitly recorded previous version is removed exactly.
  await f.writeBinary("v2");
  const result = await f.run(["--binary", f.binarySource]);
  const sha2 = await assertInstalled(f.prefix, f.binarySource, sha1);
  assert.notEqual(sha2, sha1);
  assert.match(result.stdout, /replaced a previous install/);
  assert.match(result.stdout, /dockair stop/);
  await assert.rejects(readFile(payloadPath(f.prefix, sha1)), /ENOENT/);
  assert.deepEqual((await readdir(libexecRoot(f.prefix))).sort(), ["current", "receipt", sha2].sort());
});

test("uninstall removes only owned files and preserves user data", async t => {
  const f = await fixture(t);
  // User data and unrelated executables that must survive.
  await mkdir(join(f.home, ".dockair"), { recursive: true });
  await writeFile(join(f.home, ".dockair", "docker.sock"), "user runtime state\n");
  await writeFile(join(f.home, ".dockair", "config.json"), "{}\n");
  await mkdir(join(f.prefix, "bin"), { recursive: true });
  await writeFile(join(f.prefix, "bin", "unrelated-tool"), "#!/bin/sh\nexit 0\n");
  await f.run(["--binary", f.binarySource]);
  const sha = await assertInstalled(f.prefix, f.binarySource);
  // A foreign file inside the owned directory: must survive with a warning,
  // proving there is no recursive delete.
  const foreign = join(libexecRoot(f.prefix), "user-notes.txt");
  await writeFile(foreign, "mine, not the installer's\n");

  const result = await f.run(["--uninstall"]);
  assert.match(result.stdout, /dockair stop/);
  assert.match(result.stdout, /never starts or stops/);
  assert.match(result.stdout, /~\/\.dockair.*preserved/);
  assert.match(result.stderr, /warning: leaving .*libexec\/dockair in place \(not empty\)/);
  await assertNotInstalled(f.prefix);
  await assert.rejects(readFile(payloadPath(f.prefix, sha)), /ENOENT/);
  assert.equal(await readFile(join(f.home, ".dockair", "docker.sock"), "utf8"), "user runtime state\n");
  assert.equal(await readFile(join(f.home, ".dockair", "config.json"), "utf8"), "{}\n");
  assert.ok((await stat(join(f.prefix, "bin", "unrelated-tool"))).isFile());
  assert.equal(await readFile(foreign, "utf8"), "mine, not the installer's\n");

  // Uninstall is idempotent: a second run reports nothing and removes nothing.
  const again = await f.run(["--uninstall"]);
  assert.match(again.stdout, /nothing to uninstall/);
  assert.equal(await readFile(foreign, "utf8"), "mine, not the installer's\n");
});

test("foreign files, links and symlinked parents are refused untouched", async t => {
  const f = await fixture(t);

  // (a) An unrelated regular executable at the link path is never clobbered.
  await mkdir(join(f.prefix, "bin"), { recursive: true });
  const unrelated = linkPath(f.prefix);
  await writeFile(unrelated, "#!/bin/sh\necho foreign\n");
  await chmod(unrelated, 0o755);
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /refusing: .*exists and is not a link managed by this installer/);
    return true;
  });
  assert.equal(await readFile(unrelated, "utf8"), "#!/bin/sh\necho foreign\n");
  await assert.rejects(readFile(receiptPath(f.prefix)), /ENOENT/);
  await rm(unrelated);

  // (b) A symlink pointing outside the owned install tree is never followed
  //     or replaced.
  const outside = join(f.root, "outside-target");
  await writeFile(outside, "outside\n");
  await symlink(outside, unrelated);
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /refusing: .*symlink to .*that this installer does not own/);
    return true;
  });
  assert.equal(await readlink(unrelated), outside);
  await assert.rejects(readFile(receiptPath(f.prefix)), /ENOENT/);
  await rm(unrelated);

  // (c) A symlinked bin/ parent would redirect writes and removals elsewhere.
  const shadow = join(f.root, "shadow-bin");
  await mkdir(shadow, { recursive: true });
  await mkdir(join(f.prefix, "bin"), { recursive: true });
  await rm(join(f.prefix, "bin"), { recursive: true, force: true });
  await symlink(shadow, join(f.prefix, "bin"));
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /refusing: .*is a symlink/);
    return true;
  });
  await assert.rejects(readlink(join(shadow, "dockair")), /ENOENT/);
  await rm(join(f.prefix, "bin"), { recursive: true, force: true });

  // (d) A foreign directory at the owned install path without a receipt is
  //     preserved as-is.
  await mkdir(libexecRoot(f.prefix), { recursive: true });
  const foreignFile = join(libexecRoot(f.prefix), "foreign.txt");
  await writeFile(foreignFile, "keep me\n");
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /contains files but no receipt from this installer/);
    return true;
  });
  assert.equal(await readFile(foreignFile, "utf8"), "keep me\n");
  await assert.rejects(readFile(receiptPath(f.prefix)), /ENOENT/);

  // (e) Uninstall refuses a tampered receipt and removes nothing.
  await rm(libexecRoot(f.prefix), { recursive: true, force: true });
  await f.run(["--binary", f.binarySource]);
  await writeFile(receiptPath(f.prefix), "dockair-install-receipt v1\nsha256=deadbeef\n");
  await assert.rejects(f.run(["--uninstall"]), error => {
    assert.match(error.stderr, /not a receipt written by this installer/);
    assert.match(error.stderr, /Nothing was removed/);
    return true;
  });
  assert.ok((await readlink(linkPath(f.prefix))).startsWith("../libexec/dockair/"));
});

test("failed builds and held locks leave no partial install state", async t => {
  const f = await fixture(t);

  // A failing build releases the lock and installs nothing.
  await assert.rejects(f.run([], { env: { MOCK_MAKE_FAIL: "1" } }), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /build failed/);
    return true;
  });
  await assertNotInstalled(f.prefix);
  await assert.rejects(readFile(lockPath(f.prefix)), /ENOENT/);
  const lockDirGone = await stat(lockPath(f.prefix)).then(() => false, () => true);
  assert.ok(lockDirGone, "lock directory must be cleaned up after a failed build");

  // A missing or empty prebuilt binary fails before any mutation.
  await assert.rejects(f.run(["--binary", join(f.root, "nope")]), error => {
    assert.match(error.stderr, /--binary: no such file/);
    return true;
  });
  const emptyBinary = join(f.root, "empty-binary");
  await writeFile(emptyBinary, "");
  await assert.rejects(f.run(["--binary", emptyBinary]), error => {
    assert.match(error.stderr, /--binary: file is empty/);
    return true;
  });
  await assertNotInstalled(f.prefix);

  // A held lock (another installer running) is refused and preserved.
  await mkdir(lockPath(f.prefix), { recursive: true });
  await writeFile(join(lockPath(f.prefix), "pid"), "999999\n");
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /another install\/uninstall appears to be in progress/);
    return true;
  });
  await assertNotInstalled(f.prefix);
  assert.equal(await readFile(join(lockPath(f.prefix), "pid"), "utf8"), "999999\n");
});

test("a symlinked version directory cannot delete content outside the prefix", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);

  // Reproduce the out-of-prefix deletion attempt: replace the recorded
  // version directory with a symlink whose target holds look-alike content.
  // Following it during cleanup would delete files outside the prefix.
  const outside = join(f.root, "outside-target");
  await mkdir(outside, { recursive: true });
  await writeFile(join(outside, "dockair"), "precious outside content\n");
  await writeFile(join(outside, "marker"), `dockair-version v1\nsha256=${sha1}\n`);
  await rm(join(libexecRoot(f.prefix), sha1), { recursive: true, force: true });
  await symlink(outside, join(libexecRoot(f.prefix), sha1));

  await f.writeBinary("v2");
  const result = await f.run(["--binary", f.binarySource]);
  assert.match(result.stderr, /warning: leaving/);
  await assertInstalled(f.prefix, f.binarySource, sha1);
  assert.equal(await readFile(join(outside, "dockair"), "utf8"), "precious outside content\n");
  assert.equal(await readlink(join(libexecRoot(f.prefix), sha1)), outside);

  // Uninstall must not follow it either.
  const uninstall = await f.run(["--uninstall"]);
  assert.match(uninstall.stderr, /warning: leaving/);
  assert.equal(await readFile(join(outside, "dockair"), "utf8"), "precious outside content\n");
});

test("hash-shaped names are never glob-deleted across install, upgrade and uninstall", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);
  const root = libexecRoot(f.prefix);

  // A fully valid but unrecorded version directory: only receipt-recorded
  // names may ever be deleted, so this must survive everything below.
  const unrecorded = Buffer.from("not recorded\n");
  const unrecordedSha = sha256hex(unrecorded);
  await mkdir(join(root, unrecordedSha), { recursive: true });
  await writeFile(join(root, unrecordedSha, "dockair"), unrecorded);
  await writeFile(join(root, unrecordedSha, "marker"), `dockair-version v1\nsha256=${unrecordedSha}\n`);

  // A hash-shaped name alone, with foreign content and no marker.
  const hashShaped = "a".repeat(64);
  await mkdir(join(root, hashShaped), { recursive: true });
  await writeFile(join(root, hashShaped, "dockair"), "junk\n");

  // A hash-named symlink out of the prefix.
  const outside = join(f.root, "outside-glob");
  await mkdir(outside, { recursive: true });
  await writeFile(join(outside, "dockair"), "outside glob\n");
  await symlink(outside, join(root, "b".repeat(64)));

  // Plain foreign entries.
  await writeFile(join(root, "notes.txt"), "mine\n");
  await mkdir(join(root, "stuff"), { recursive: true });
  await writeFile(join(root, "stuff", "x"), "y\n");

  await f.writeBinary("v2");
  await f.run(["--binary", f.binarySource]);
  await f.run(["--uninstall"]);

  assert.equal(await readFile(join(root, unrecordedSha, "dockair"), "utf8"), "not recorded\n");
  assert.equal(await readFile(join(root, hashShaped, "dockair"), "utf8"), "junk\n");
  assert.equal(await readFile(join(outside, "dockair"), "utf8"), "outside glob\n");
  assert.equal(await readlink(join(root, "b".repeat(64))), outside);
  assert.equal(await readFile(join(root, "notes.txt"), "utf8"), "mine\n");
  assert.equal(await readFile(join(root, "stuff", "x"), "utf8"), "y\n");
  // Exactly the seeded unknown entries remain: both recorded installs are
  // gone and nothing else was touched.
  const v2sha = sha256hex(await readFile(f.binarySource));
  await assert.rejects(readFile(payloadPath(f.prefix, sha1)), /ENOENT/);
  await assert.rejects(readFile(payloadPath(f.prefix, v2sha)), /ENOENT/);
  assert.deepEqual(
    (await readdir(root)).sort(),
    [unrecordedSha, hashShaped, "b".repeat(64), "notes.txt", "stuff"].sort(),
  );
});

test("a failed upgrade preserves the old executable and metadata", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);
  const before = await ownedState(f.prefix, sha1);

  // A build failing during an upgrade must not touch the installed state.
  await f.writeBinary("v2");
  await assert.rejects(f.run([], { env: { MOCK_MAKE_FAIL: "1" } }), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /build failed/);
    return true;
  });
  assert.deepEqual(await ownedState(f.prefix, sha1), before);
  const run = await execute(linkPath(f.prefix), ["hello"], { timeout: 5000 });
  assert.equal(run.stdout.trim(), "dockair fixture v1 hello");
});

test("a staged copy failure commits nothing and cleans its staging", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);
  const before = await ownedState(f.prefix, sha1);

  await f.writeBinary("v2");
  await assert.rejects(f.run(["--binary", f.binarySource], { env: { MOCK_CP_FAIL: "1" } }), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /cannot stage/);
    return true;
  });
  // Old link, current pointer, receipt and payload all unchanged; no staging
  // leftovers and no new version directory.
  assert.deepEqual(await ownedState(f.prefix, sha1), before);
  assert.deepEqual((await readdir(libexecRoot(f.prefix))).sort(), before.entries);
  const run = await execute(linkPath(f.prefix), ["hello"], { timeout: 5000 });
  assert.equal(run.stdout.trim(), "dockair fixture v1 hello");
});

test("conflicting link, receipt and current state is refused untouched", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);
  const goodReceipt = await readFile(receiptPath(f.prefix), "utf8");

  // (a) A link with a legacy (hash-path) target this installer does not own.
  await rm(linkPath(f.prefix));
  await symlink(`../libexec/dockair/${sha1}/dockair`, linkPath(f.prefix));
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /refusing: .*symlink to .*that this installer does not own/);
    return true;
  });
  assert.equal(await readlink(linkPath(f.prefix)), `../libexec/dockair/${sha1}/dockair`);
  await rm(linkPath(f.prefix));
  await symlink("../libexec/dockair/current/dockair", linkPath(f.prefix));

  // (b) A receipt recording versions the current pointer does not match.
  const conflicting = `dockair-install-receipt v2\nsha256=${"a".repeat(64)}\nprevious=${"b".repeat(64)}\n`;
  await writeFile(receiptPath(f.prefix), conflicting);
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /records/);
    assert.match(error.stderr, /remove it manually/);
    return true;
  });
  assert.equal(await readFile(receiptPath(f.prefix), "utf8"), conflicting);
  await writeFile(receiptPath(f.prefix), goodReceipt);

  // (c) A real directory where the current symlink belongs.
  await rm(currentPath(f.prefix));
  await mkdir(currentPath(f.prefix));
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /exists and is not a symlink/);
    return true;
  });
  await rm(currentPath(f.prefix), { recursive: true });
  await symlink(sha1, currentPath(f.prefix));

  // (d) A link without any receipt.
  await rm(receiptPath(f.prefix));
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /no receipt was found/);
    return true;
  });
  await writeFile(receiptPath(f.prefix), goodReceipt);

  // (e) A current pointer that is not a version digest.
  await rm(currentPath(f.prefix));
  await symlink("not-a-digest", currentPath(f.prefix));
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /points at 'not-a-digest' that this installer does not own/);
    return true;
  });

  // Whatever was refused, the owned payload survived byte-for-byte.
  assert.equal(await readFile(payloadPath(f.prefix, sha1), "utf8"), "#!/bin/sh\necho \"dockair fixture v1 $*\"\n");
});

test("a version marker with trailing text is never trusted for deletion", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha1 = await assertInstalled(f.prefix, f.binarySource);

  // Unterminated trailing text after the two exact lines: invalid.
  await writeFile(markerPath(f.prefix, sha1), `dockair-version v1\nsha256=${sha1}\nEXTRA`);
  await f.writeBinary("v2");
  let result = await f.run(["--binary", f.binarySource]);
  assert.match(result.stderr, /warning: leaving/);
  const sha2 = await assertInstalled(f.prefix, f.binarySource, sha1);
  assert.equal(await readFile(markerPath(f.prefix, sha1), "utf8"), `dockair-version v1\nsha256=${sha1}\nEXTRA`);
  assert.equal(await readFile(payloadPath(f.prefix, sha1), "utf8"), "#!/bin/sh\necho \"dockair fixture v1 $*\"\n");

  // Terminated trailing text is invalid too.
  await writeFile(markerPath(f.prefix, sha1), `dockair-version v1\nsha256=${sha1}\nEXTRA\n`);
  await f.writeBinary("v3");
  result = await f.run(["--binary", f.binarySource]);
  assert.match(result.stderr, /warning: leaving/);
  await assertInstalled(f.prefix, f.binarySource, sha2);
  assert.equal(await readFile(markerPath(f.prefix, sha1), "utf8"), `dockair-version v1\nsha256=${sha1}\nEXTRA\n`);
});

test("a receipt with trailing text is refused and nothing is removed", async t => {
  const f = await fixture(t);
  await f.run(["--binary", f.binarySource]);
  const sha = await assertInstalled(f.prefix, f.binarySource);
  const good = await readFile(receiptPath(f.prefix), "utf8");
  const payload = await readFile(f.binarySource, "utf8");

  for (const extra of ["EXTRA", "EXTRA\n"]) {
    await writeFile(receiptPath(f.prefix), `${good}${extra}`);
    await assert.rejects(f.run(["--binary", f.binarySource]), error => {
      assert.match(error.stderr, /not a receipt written by this installer/);
      return true;
    });
    await assert.rejects(f.run(["--uninstall"]), error => {
      assert.match(error.stderr, /Nothing was removed/);
      return true;
    });
    // The tampered state is preserved untouched by both refusals.
    assert.equal(await readFile(receiptPath(f.prefix), "utf8"), `${good}${extra}`);
    assert.equal(await readlink(linkPath(f.prefix)), "../libexec/dockair/current/dockair");
    assert.equal(await readlink(currentPath(f.prefix)), sha);
    assert.equal(await readFile(payloadPath(f.prefix, sha), "utf8"), payload);
  }
});

test("an install interrupted before the receipt can be retried and uninstalled", async t => {
  const f = await fixture(t, { mktempMock: true });
  // Interrupt after the payload commit: call 1 stages the payload, call 2
  // stages the receipt and fails there.
  await assert.rejects(f.run(["--binary", f.binarySource], { env: { MOCK_MKTEMP_FAIL_AT: "2" } }), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /cannot stage the receipt/);
    return true;
  });
  const sha = sha256hex(await readFile(f.binarySource));
  // The committed version directory is preserved exactly and alone: no
  // receipt, no staging leftovers, no link or current pointer.
  assert.deepEqual((await readdir(libexecRoot(f.prefix))).sort(), [sha]);
  assert.equal(await readFile(markerPath(f.prefix, sha), "utf8"), `dockair-version v1\nsha256=${sha}\n`);
  assert.equal(await readFile(payloadPath(f.prefix, sha), "utf8"), await readFile(f.binarySource, "utf8"));
  await assertNotInstalled(f.prefix);

  // A retry with the same source reuses the preserved version directory.
  const result = await f.run(["--binary", f.binarySource]);
  assert.equal(result.stderr, "");
  await assertInstalled(f.prefix, f.binarySource);
  assert.deepEqual((await readdir(libexecRoot(f.prefix))).sort(), ["current", "receipt", sha].sort());

  // A full uninstall then removes everything the receipt records.
  await f.run(["--uninstall"]);
  await assertNotInstalled(f.prefix);
  assert.equal(await stat(libexecRoot(f.prefix)).then(() => "present", error => error.code), "ENOENT");
});

test("retrying with a different source preserves the interrupted version directory", async t => {
  const f = await fixture(t, { mktempMock: true });
  await assert.rejects(f.run(["--binary", f.binarySource], { env: { MOCK_MKTEMP_FAIL_AT: "2" } }), error => {
    assert.match(error.stderr, /cannot stage the receipt/);
    return true;
  });
  const sha1 = sha256hex(await readFile(f.binarySource));
  const v1 = "#!/bin/sh\necho \"dockair fixture v1 $*\"\n";

  await f.writeBinary("v2");
  const result = await f.run(["--binary", f.binarySource]);
  assert.equal(result.stderr, "");
  const sha2 = await assertInstalled(f.prefix, f.binarySource);
  assert.notEqual(sha2, sha1);
  // The interrupted version directory survives byte-for-byte, unrecorded.
  assert.equal(await readFile(markerPath(f.prefix, sha1), "utf8"), `dockair-version v1\nsha256=${sha1}\n`);
  assert.equal(await readFile(payloadPath(f.prefix, sha1), "utf8"), v1);

  // Uninstall removes only the recorded version and preserves the orphan.
  await f.run(["--uninstall"]);
  await assert.rejects(readFile(payloadPath(f.prefix, sha2)), /ENOENT/);
  assert.equal(await readFile(payloadPath(f.prefix, sha1), "utf8"), v1);
  assert.deepEqual((await readdir(libexecRoot(f.prefix))).sort(), [sha1]);
});

test("a hash-named directory without verified content is not a preserved version", async t => {
  const f = await fixture(t);
  const sha = sha256hex(await readFile(f.binarySource));
  await mkdir(libexecRoot(f.prefix), { recursive: true });
  await mkdir(join(libexecRoot(f.prefix), sha), { recursive: true });
  await writeFile(join(libexecRoot(f.prefix), sha, "dockair"), "payload that does not hash to the name\n");
  await writeFile(join(libexecRoot(f.prefix), sha, "marker"), `dockair-version v1\nsha256=${sha}\n`);
  await assert.rejects(f.run(["--binary", f.binarySource]), error => {
    assert.match(error.stderr, /contains files but no receipt/);
    return true;
  });
  assert.equal(await readFile(join(libexecRoot(f.prefix), sha, "dockair"), "utf8"), "payload that does not hash to the name\n");
});

test("foreign staging-name content is never removed on install or uninstall", async t => {
  const f = await fixture(t);
  const root = libexecRoot(f.prefix);
  const precious = join(root, ".staging.zzz999");
  // A staging-shaped directory holding arbitrary foreign content: exactly
  // what earlier cleanup removed by name alone.
  await mkdir(precious, { recursive: true });
  await writeFile(join(precious, "dockair"), "precious foreign staging content\n");
  await writeFile(join(precious, "notes.txt"), "mine\n");

  await f.run(["--binary", f.binarySource]);
  assert.equal(await readFile(join(precious, "dockair"), "utf8"), "precious foreign staging content\n");
  assert.equal(await readFile(join(precious, "notes.txt"), "utf8"), "mine\n");

  await f.writeBinary("v2");
  await f.run(["--binary", f.binarySource]);
  assert.equal(await readFile(join(precious, "dockair"), "utf8"), "precious foreign staging content\n");

  const result = await f.run(["--uninstall"]);
  assert.match(result.stderr, /warning: leaving/);
  assert.equal(await readFile(join(precious, "dockair"), "utf8"), "precious foreign staging content\n");
  assert.equal(await readFile(join(precious, "notes.txt"), "utf8"), "mine\n");
});

test("new staging directories are cleaned up on handled failure", async t => {
  const f = await fixture(t);
  const root = libexecRoot(f.prefix);
  const foreign = join(root, ".staging.zzz999");
  await mkdir(foreign, { recursive: true });
  await writeFile(join(foreign, "dockair"), "precious foreign staging content\n");

  // A staged copy failure must remove the staging directory this run
  // created - and only that one.
  await assert.rejects(f.run(["--binary", f.binarySource], { env: { MOCK_CP_FAIL: "1" } }), error => {
    assert.match(error.stderr, /cannot stage/);
    return true;
  });
  assert.deepEqual((await readdir(root)).filter(name => name.startsWith(".staging.")), [".staging.zzz999"]);
  assert.equal(await readFile(join(foreign, "dockair"), "utf8"), "precious foreign staging content\n");
  await assertNotInstalled(f.prefix);
  assert.equal(await stat(lockPath(f.prefix)).then(() => "present", error => error.code), "ENOENT");
});

test("option values that look like options or span lines are rejected", async t => {
  const f = await fixture(t);
  const cases = [
    [["--prefix", "-x"], /begins with '-'/],
    [["--prefix=-x"], /begins with '-'/],
    [["--binary", "-x"], /begins with '-'/],
    [["--binary=-x"], /begins with '-'/],
    [["--prefix", "a\nb"], /newline or carriage return/],
    [["--prefix", "a\rb"], /newline or carriage return/],
    [["--binary", "a\nb"], /newline or carriage return/],
    [["--binary=a\rb"], /newline or carriage return/],
  ];
  for (const [args, message] of cases) {
    await assert.rejects(f.run(args), error => {
      assert.equal(error.code, 2);
      assert.match(error.stderr, /requires a PATH/);
      assert.match(error.stderr, message);
      return true;
    });
    await assertNotInstalled(f.prefix);
  }
});

test("PATH guidance is shell-safe for apostrophes, dollars and backticks", async t => {
  const f = await fixture(t);
  const weird = join(f.home, "lo'cal $dol`lar` dir");
  const result = await f.run(["--prefix", weird, "--binary", f.binarySource]);
  assert.equal(result.stderr, "");
  await assertInstalled(weird, f.binarySource);
  const exportLine = await assertPathGuidance(result.stdout, weird);
  const run = await execute("/bin/sh", ["-c", `${exportLine}\ndockair quoted`], { cwd: f.workdir, timeout: 5000 });
  assert.equal(run.stdout.trim(), "dockair fixture v1 quoted");
});

async function setupMocks(f, { ready = true, answer = "No" } = {}) {
  const action = 'printf "%s\\n" "$*" >> "$SETUP_ACTIONS"; exit 97';
  const commands = {
    container: ready ? `case "$*" in
      --version) echo 'container CLI version 1.7.1' ;;
      'system status') printf 'status running\\nserver.version 1.7.1\\n' ;;
      *) ${action} ;;
    esac` : null,
    docker: ready ? `if [ "$1" = --config ]; then shift 2; fi
      case "$*" in
        --version) echo 'Docker version 29.9.3' ;;
        'compose version') exit "\${MOCK_COMPOSE_EXIT:-0}" ;;
        'buildx version') exit "\${MOCK_BUILDX_EXIT:-0}" ;;
        'context inspect dockair --format {{.Endpoints.docker.Host}}') exit 1 ;;
        *) ${action} ;;
      esac` : null,
    launchctl: "exit 0",
    osascript: `printf '%s\\n' "$2" >> "$SETUP_PROMPTS"\nprintf '%s\\n' '${answer}'`,
    brew: action,
    open: action,
  };
  for (const [name, body] of Object.entries(commands)) {
    if (body === null) continue;
    await writeFile(join(f.mockbin, name), `#!/bin/sh\n${body}\n`);
    await chmod(join(f.mockbin, name), 0o755);
  }
  return {
    SETUP_ACTIONS: join(f.root, "setup-actions"),
    SETUP_PROMPTS: join(f.root, "setup-prompts"),
    SHELL: "/bin/zsh",
  };
}

test("--check is read-only even with --interactive and reports complete prerequisites", async t => {
  for (const ready of [true, false]) {
    const f = await fixture(t);
    const env = await setupMocks(f, { ready, answer: "Yes" });
    const args = ["--check", "--interactive", "--prefix", f.prefix, "--binary", f.binarySource];
    if (ready) {
      const result = await f.run(args, { env });
      assert.match(result.stdout, /Apple Container: Ready/);
      assert.match(result.stdout, /Docker CLI:      Ready/);
      assert.match(result.stdout, /Compose plugin:\s+Ready/);
      assert.match(result.stdout, /Buildx plugin:\s+Ready/);
      const partial = await f.run(args, { env: { ...env, MOCK_COMPOSE_EXIT: "1" } });
      assert.match(partial.stdout, /Compose plugin:\s+Unavailable .*docker compose version/);
      assert.match(partial.stdout, /Buildx plugin:\s+Ready/);
    } else {
      await assert.rejects(f.run(args, { env }), error => {
        assert.equal(error.code, 1);
        assert.match(error.stdout, /Apple Container: Missing/);
        return true;
      });
    }
    for (const path of [f.prefix, env.SETUP_ACTIONS, env.SETUP_PROMPTS]) {
      await assert.rejects(stat(path), /ENOENT/);
    }
  }
});

test("--check rejects a missing prebuilt payload without installation or prompts", async t => {
  const f = await fixture(t);
  const env = await setupMocks(f, { answer: "Yes" });
  await assert.rejects(f.run(["--check", "--interactive", "--binary", join(f.root, "missing")], { env }), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /--binary: no such file/);
    return true;
  });
  for (const path of [f.prefix, env.SETUP_ACTIONS, env.SETUP_PROMPTS]) {
    await assert.rejects(stat(path), /ENOENT/);
  }
});

test("--non-interactive installs but never accepts optional setup actions", async t => {
  const f = await fixture(t);
  const env = await setupMocks(f, { ready: false, answer: "Yes" });
  const result = await f.run(["--non-interactive", "--binary", f.binarySource], { env });
  await assertInstalled(f.prefix, f.binarySource);
  assert.match(result.stdout, /runtime setup is incomplete/);
  for (const path of [env.SETUP_ACTIONS, env.SETUP_PROMPTS, join(f.home, ".zshrc"), join(f.home, ".docker")]) {
    await assert.rejects(stat(path), /ENOENT/);
  }
});

test("native No answers through the installer leave profile services and contexts unchanged", async t => {
  const f = await fixture(t);
  const env = await setupMocks(f);
  await writeFile(f.binarySource, '#!/bin/sh\ncase "$1" in status) exit 1;; *) printf "%s\\n" "$*" >> "$SETUP_ACTIONS"; exit 97;; esac\n');
  await writeFile(join(f.home, ".zshrc"), "# existing profile\n");
  await f.run(["--interactive", "--binary", f.binarySource], { env });
  await assertInstalled(f.prefix, f.binarySource);
  const prompts = await readFile(env.SETUP_PROMPTS, "utf8");
  assert.match(prompts, /Add dockair to your PATH/);
  assert.match(prompts, /Start the DockAir gateway/);
  assert.match(prompts, /Create the DockAir Docker context/);
  assert.equal(await readFile(join(f.home, ".zshrc"), "utf8"), "# existing profile\n");
  await assert.rejects(stat(env.SETUP_ACTIONS), /ENOENT/);
  await assert.rejects(stat(join(f.home, ".docker")), /ENOENT/);
});

test("source install rejects Swift 6.1 before a build or prefix write", async t => {
  const f = await fixture(t);
  await writeFile(join(f.mockbin, "xcrun"), "#!/bin/sh\necho 'swift-driver version: 1.127.4 Apple Swift version 6.1'\n");
  await assert.rejects(f.run(["--non-interactive"]), error => {
    assert.equal(error.code, 1);
    assert.match(error.stdout, /build toolchain: Incompatible/);
    assert.match(error.stderr, /Swift 6.2\+/);
    return true;
  });
  await assert.rejects(stat(f.prefix), /ENOENT/);
  await assert.rejects(stat(join(f.repo, "bin")), /ENOENT/);
});

test("success guidance names container system prerequisites before dockair commands", async t => {
  for (const mode of ["source", "binary"]) {
    const f = await fixture(t);
    const result = mode === "source" ? await f.run([]) : await f.run(["--binary", f.binarySource]);
    const stdout = result.stdout;
    const at = needle => {
      const index = stdout.indexOf(needle);
      assert.ok(index >= 0, `missing ${JSON.stringify(needle)} in:\n${stdout}`);
      return index;
    };
    assert.ok(at("container system status") < at("dockair doctor"), "container status must be printed before dockair doctor");
    assert.ok(at("container system start") < at("dockair start"), "container start must be printed before dockair start");
    at("signed Apple Container");
    at("Docker CLI");
    assert.match(stdout, /separately/);
    assert.match(stdout, /not download/);
    assert.match(stdout, /Swift/);
    assert.match(stdout, /dependenc/);
    await assertInstalled(f.prefix, f.binarySource);
  }
});
