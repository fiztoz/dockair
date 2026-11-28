// Regressions for scripts/install-setup.sh, the guided setup helper the
// installer sources. Everything runs against an isolated HOME and a PATH that
// contains only mocks plus symlinks to the real file tools, so no real GUI,
// network, package install, service, global prefix or repository file is ever
// touched. Dialogs are mocked at the osascript/launchctl boundary; terminal
// prompts run under a real pty via script(1) so /dev/tty behavior is genuine,
// and non-pty runs are detached so they never inherit a controlling terminal.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { chmod, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, unlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "./test-harness.mjs";

const setupScript = fileURLToPath(new URL("../../scripts/install-setup.sh", import.meta.url));

// Real tools install-setup.sh and the mocks shell out to besides the mocks.
const REAL_TOOLS = ["cat", "chmod", "cp", "mktemp", "mv", "rm", "sed", "stat", "tail"];

function realToolPath(name) {
  return execFileSync("/bin/sh", ["-c", `command -v ${name}`], { encoding: "utf8" }).trim();
}

function shQuote(value) {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

// Every mock logs one pipe-separated line per call into $MOCK_CALL_LOG. Lines
// end with |env:<flags>| so tests can assert which DOCKER_*/DOCKAIR_* variables
// were visible to a command without ever recording their values.
const MOCK_OSASCRIPT = `#!/bin/sh
n=0
if [ -f "$MOCK_STATE/osascript-n" ]; then n=$(cat "$MOCK_STATE/osascript-n"); fi
n=$((n + 1))
printf '%s\\n' "$n" > "$MOCK_STATE/osascript-n"
{
  printf 'osascript'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
printf '%s\\0' "$@" > "$MOCK_STATE/osascript-args-$n"
cat > "$MOCK_STATE/osascript-script-$n"
case "$MOCK_OSASCRIPT_MODE" in
  cancel) echo "execution error: User canceled. (-128)" >&2; exit 1 ;;
  fail) echo "execution error: simulated osascript failure" >&2; exit 1 ;;
esac
printf '%s\\n' "$MOCK_OSASCRIPT_ANSWER"
exit 0
`;

const MOCK_LAUNCHCTL = `#!/bin/sh
{
  printf 'launchctl'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
exit "$MOCK_LAUNCHCTL_EXIT"
`;

const MOCK_OPEN = `#!/bin/sh
{
  printf 'open'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
exit "\${MOCK_OPEN_EXIT:-0}"
`;

const MOCK_BREW = `#!/bin/sh
{
  printf 'brew'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
if [ "$1" = "install" ] && [ "$2" = "docker" ]; then
  cp "$MOCK_DOCKER_TEMPLATE" "$MOCK_BIN/docker" || exit 1
  chmod 755 "$MOCK_BIN/docker" || exit 1
fi
exit "$MOCK_BREW_EXIT"
`;

const MOCK_CONTAINER = `#!/bin/sh
{
  printf 'container'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
case "$1" in
  --version)
    if [ "$MOCK_CONTAINER_VERSION_EXIT" != 0 ]; then
      echo "mock container: version failed" >&2
      exit "$MOCK_CONTAINER_VERSION_EXIT"
    fi
    printf '%s\\n' "$MOCK_CONTAINER_VERSION_OUTPUT"
    exit 0 ;;
  system)
    case "$2" in
      status) printf '%s\\n' "$MOCK_CONTAINER_STATUS_OUTPUT"; exit "$MOCK_CONTAINER_STATUS_EXIT" ;;
      start) exit "$MOCK_CONTAINER_START_EXIT" ;;
    esac ;;
esac
echo "mock container: unexpected arguments: $*" >&2
exit 64
`;

// Records DOCKER_* presence (never values) as env flags: X = set, - = cleared.
const MOCK_DOCKER = `#!/bin/sh
a=\${DOCKER_HOST+X}
b=\${DOCKER_CONTEXT+X}
c=\${DOCKER_CONFIG+X}
d=\${DOCKER_TLS_VERIFY+X}
e=\${DOCKER_CERT_PATH+X}
f=\${DOCKER_API_VERSION+X}
{
  printf 'docker'
  for arg in "$@"; do printf '|%s' "$arg"; done
  printf '|env:%s%s%s%s%s%s|' "\${a:--}" "\${b:--}" "\${c:--}" "\${d:--}" "\${e:--}" "\${f:--}"
  printf '\\n'
} >> "$MOCK_CALL_LOG"
case "$1" in
  --version)
    echo "Docker version 28.0.1, build mock"
    exit "$MOCK_DOCKER_VERSION_EXIT" ;;
  compose|buildx)
    [ "$2" = version ] && exit 0 ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --config) shift 2; continue ;;
    context) break ;;
    *) shift ;;
  esac
done
# Context errors may echo endpoints with credentials on stderr.
if [ -n "$MOCK_DOCKER_CONTEXT_STDERR" ]; then
  printf '%s\\n' "$MOCK_DOCKER_CONTEXT_STDERR" >&2
fi
case "$2" in
  inspect)
    if [ -n "$MOCK_DOCKER_CONTEXT_HOST" ]; then
      printf '%s\\n' "$MOCK_DOCKER_CONTEXT_HOST"
      exit 0
    fi
    echo "no such context: dockair" >&2
    exit 1 ;;
  create) exit "$MOCK_DOCKER_CREATE_EXIT" ;;
  use) exit 0 ;;
esac
echo "mock docker: unexpected arguments: $*" >&2
exit 64
`;

const MOCK_XCRUN = `#!/bin/sh
{
  printf 'xcrun|DEVELOPER_DIR=%s' "$DEVELOPER_DIR"
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
if [ "$1" = "swift" ] && [ "$2" = "--version" ]; then
  printf '%s\\n' "$MOCK_SWIFT_OUTPUT"
  exit 0
fi
echo "mock xcrun: unexpected arguments: $*" >&2
exit 64
`;

const MOCK_XCODE_SELECT = `#!/bin/sh
{
  printf 'xcode-select'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
if [ "$1" = "-p" ]; then
  printf '%s\\n' "$MOCK_XCODE_SELECT_PATH"
  exit 0
fi
echo "mock xcode-select: unexpected arguments: $*" >&2
exit 64
`;

// Replaces mv to force the final profile rename to fail (bash resolves mv
// through PATH, so this simulates a failed edit after the backup exists).
const MOCK_MV_FAIL = `#!/bin/sh
{
  printf 'mv'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
echo "mock mv: simulated rename failure" >&2
exit 1
`;

// Exists only so "command -v make" succeeds; must never actually run.
const MOCK_MAKE = `#!/bin/sh
{
  printf 'make'
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\\n'
} >> "$MOCK_CALL_LOG"
echo "mock make: must not be invoked by install-setup.sh" >&2
exit 64
`;

// Stand-in for the installed dockair binary used by setup_finish. Also logs
// DOCKAIR_* presence (never values) to prove explicit flags win over ambient.
const MOCK_DOCKAIR = `#!/bin/sh
a=\${DOCKAIR_HOME+X}
b=\${DOCKAIR_SOCKET+X}
c=\${DOCKAIR_CONTAINER+X}
d=\${DOCKAIR_INIT_IMAGE+X}
e=\${DOCKAIR_BUILDKIT_SOCKET+X}
{
  printf 'dockair'
  for arg in "$@"; do printf '|%s' "$arg"; done
  printf '|env:%s%s%s%s%s|' "\${a:--}" "\${b:--}" "\${c:--}" "\${d:--}" "\${e:--}"
  printf '\\n'
} >> "$MOCK_CALL_LOG"
case "$1" in
  status) exit "$MOCK_DOCKAIR_STATUS_EXIT" ;;
  start) exit "$MOCK_DOCKAIR_START_EXIT" ;;
esac
echo "mock dockair: unexpected arguments: $*" >&2
exit 64
`;

// Real `container system status` table output: TableOutput pads the FIELD
// column to the longest field plus two spaces and prints rows in payload
// order (status, client.*, host.*, server.*, paths.*, resources).
function statusTable(rows) {
  const all = [["FIELD", "VALUE"], ...rows];
  const width = Math.max(...all.map(row => row[0].length)) + 2;
  return all.map(row => row[0].padEnd(width) + row[1]).join("\n") + "\n";
}

const REAL_STATUS_RUNNING = statusTable([
  ["status", "running"],
  ["client.version", "1.7.1"],
  ["client.build", "release"],
  ["client.commit", "a15b460"],
  ["host.os", "Version 26.2 (Build 25C5350e)"],
  ["host.architecture", "arm64"],
  ["host.cpus", "10"],
  ["server.version", "1.7.1"],
  ["server.build", "release"],
  ["server.commit", "deadbeef"],
  ["server.appName", "container-apiserver"],
  ["paths.appRoot", "/Users/user/Library/Application Support/com.apple.container"],
  ["paths.installRoot", "/usr/local"],
  ["paths.logRoot", "/var/log/com.apple.container"],
  ["containers.total", "0"],
  ["containers.running", "0"],
  ["images.total", "0"],
]);

const DRIVER = `#!/bin/bash
set -eu
uid=$TEST_UID
setup_mode=$TEST_MODE
setup_from_source=$TEST_FROM_SOURCE
setup_xcode_developer=$TEST_XCODE_DEVELOPER
if [ "$TEST_REDIRECT" = "1" ]; then
  # Interleave helper output with mock calls in one log so tests can assert
  # ordering: report before prompts, rechecks after approved actions.
  exec >>"$MOCK_CALL_LOG" 2>&1
fi
. "$TEST_SCRIPT"
report_vars() {
  printf 'build=%s/%s\\n' "$setup_build_ready" "$setup_build_status"
  printf 'runtime=%s/%s\\n' "$setup_runtime_ready" "$setup_runtime_status"
  printf 'docker=%s/%s\\n' "$setup_docker_ready" "$setup_docker_status"
  printf 'container_bin=%s\\n' "$setup_container_bin"
  printf 'container_version=%s\\n' "$setup_container_version"
}
case "$TEST_ACTION" in
  source-only) printf 'sourced\\n' ;;
  detect) setup_detect; report_vars ;;
  report) setup_detect; setup_report ;;
  prepare) setup_prepare; printf 'prepare_rc=%s\\n' "$?" ;;
  ready) setup_detect; rc=0; setup_ready || rc=$?; printf 'ready_rc=%s\\n' "$rc" ;;
  confirm) rc=0; setup_confirm "$TEST_TITLE" "$TEST_MESSAGE" || rc=$?; printf 'confirm_rc=%s\\n' "$rc" ;;
  confirm-twice)
    rc=0; setup_confirm "$TEST_TITLE" "$TEST_MESSAGE" || rc=$?; printf 'confirm_rc_1=%s\\n' "$rc"
    rc=0; setup_confirm "$TEST_TITLE2" "$TEST_MESSAGE2" || rc=$?; printf 'confirm_rc_2=%s\\n' "$rc" ;;
  confirm-seq)
    i=1
    while [ "$i" -le "$TEST_SEQ_COUNT" ]; do
      rc=0; setup_confirm "title $i" "message $i" || rc=$?
      printf 'confirm_rc_%s=%s\\n' "$i" "$rc"
      i=$((i + 1))
    done ;;
  finish) setup_finish "$TEST_PREFIX" "$TEST_BINARY"; printf 'finish_rc=%s\\n' "$?" ;;
  *) echo "unknown TEST_ACTION: $TEST_ACTION" >&2; exit 2 ;;
esac
`;

// Isolated fixture: temp root with a private HOME, a mock-only PATH, a call
// log shared by the helper output and every mock, and mock state files.
async function fixture(t, options = {}) {
  const root = await realpath(await mkdtemp(join(tmpdir(), "dockair-setup-")));
  t.after(() => rm(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const mockbin = join(root, "mockbin");
  const state = join(root, "state");
  const workdir = join(root, "elsewhere");
  await Promise.all([
    mkdir(home, { recursive: true }),
    mkdir(mockbin, { recursive: true }),
    mkdir(state, { recursive: true }),
    mkdir(workdir, { recursive: true }),
  ]);

  const mocks = {
    osascript: MOCK_OSASCRIPT,
    launchctl: MOCK_LAUNCHCTL,
    open: options.open === false ? null : MOCK_OPEN,
    container: options.container === false ? null : MOCK_CONTAINER,
    docker: options.docker === false ? null : MOCK_DOCKER,
    xcrun: options.xcrun === false ? null : MOCK_XCRUN,
    "xcode-select": options.xcodeSelect === false ? null : MOCK_XCODE_SELECT,
    make: options.make === false ? null : MOCK_MAKE,
    brew: options.brew === false ? null : MOCK_BREW,
  };
  for (const [name, body] of Object.entries(mocks)) {
    if (body === null) continue;
    const path = join(mockbin, name);
    await writeFile(path, body);
    await chmod(path, 0o755);
  }
  for (const tool of REAL_TOOLS) {
    if (tool === "mv" && options.mvFails) {
      const path = join(mockbin, "mv");
      await writeFile(path, MOCK_MV_FAIL);
      await chmod(path, 0o755);
      continue;
    }
    await symlink(realToolPath(tool), join(mockbin, tool));
  }

  // Docker mock template the brew mock installs on "brew install docker".
  const dockerTemplate = join(state, "docker-template");
  await writeFile(dockerTemplate, MOCK_DOCKER);
  await chmod(dockerTemplate, 0o755);

  // Mock dockair binary used as INSTALLED_BINARY by setup_finish.
  const dockairBinary = join(root, "installed-dockair");
  await writeFile(dockairBinary, MOCK_DOCKAIR);
  await chmod(dockairBinary, 0o755);

  const driver = join(root, "driver.sh");
  await writeFile(driver, DRIVER);
  await chmod(driver, 0o755);

  let runNumber = 0;
  const baseEnv = {
    PATH: mockbin,
    HOME: home,
    MOCK_STATE: state,
    MOCK_BIN: mockbin,
    MOCK_DOCKER_TEMPLATE: dockerTemplate,
    MOCK_OSASCRIPT_MODE: "ok",
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_LAUNCHCTL_EXIT: "0",
    MOCK_BREW_EXIT: "0",
    MOCK_OPEN_EXIT: "0",
    MOCK_CONTAINER_VERSION_OUTPUT: "container CLI version 1.7.1 (build: release, commit: a15b460)",
    MOCK_CONTAINER_VERSION_EXIT: "0",
    MOCK_CONTAINER_STATUS_OUTPUT: REAL_STATUS_RUNNING,
    MOCK_CONTAINER_STATUS_EXIT: "0",
    MOCK_CONTAINER_START_EXIT: "0",
    MOCK_DOCKER_VERSION_EXIT: "0",
    MOCK_DOCKER_CONTEXT_HOST: "",
    MOCK_DOCKER_CONTEXT_STDERR: "",
    MOCK_DOCKER_CREATE_EXIT: "0",
    MOCK_DOCKAIR_STATUS_EXIT: "1",
    MOCK_DOCKAIR_START_EXIT: "0",
    MOCK_SWIFT_OUTPUT: "Apple Swift version 6.2 (swiftlang-6.2.0.12.3 clang-1700.0.13.5)",
    MOCK_XCODE_SELECT_PATH: "/Library/Developer/CommandLineTools",
    TEST_SCRIPT: setupScript,
    TEST_UID: String(process.getuid()),
    TEST_MODE: "interactive",
    TEST_FROM_SOURCE: "1",
    TEST_XCODE_DEVELOPER: join(root, "no-full-xcode"),
    TEST_REDIRECT: "1",
    TEST_ACTION: "detect",
    TEST_TITLE: "",
    TEST_MESSAGE: "",
    TEST_TITLE2: "",
    TEST_MESSAGE2: "",
    TEST_SEQ_COUNT: "0",
    TEST_PREFIX: join(home, ".local"),
    TEST_BINARY: dockairBinary,
    SHELL: "/bin/zsh",
  };

  // Reset mock dialog state and give each run its own call log so ordering
  // assertions are per-run.
  async function prepareRun(env) {
    runNumber += 1;
    await rm(join(state, "osascript-n"), { force: true });
    const callLog = join(root, `calls-${runNumber}.log`);
    await writeFile(callLog, "");
    return { callLog, env: { ...baseEnv, MOCK_CALL_LOG: callLog, ...env } };
  }

  function runProcess(command, args, env, timeout) {
    return new Promise((resolve, reject) => {
      // Detached: no controlling terminal is inherited, so /dev/tty prompts
      // can never silently consume real keyboard input.
      const child = spawn(command, args, {
        cwd: workdir,
        env,
        detached: true,
        stdio: ["ignore", "ignore", "ignore"],
      });
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        reject(new Error(`timed out: ${command} ${args.join(" ")}`));
      }, timeout);
      child.on("error", error => {
        clearTimeout(timer);
        reject(error);
      });
      child.on("exit", code => {
        clearTimeout(timer);
        if (code === 0) resolve();
        else reject(new Error(`exit ${code}: ${command} ${args.join(" ")}`));
      });
    });
  }

  const run = async (env = {}) => {
    const { callLog, env: runEnv } = await prepareRun(env);
    await runProcess("/bin/bash", [driver], runEnv, 10000);
    return readFile(callLog, "utf8");
  };

  // Real pty run via script(1): bash gets a controlling terminal so /dev/tty
  // prompts and [ -t 0 ] / [ -t 1 ] behave exactly as in a terminal. Answers
  // are fed to the pty after a short delay and its input stays open until the
  // command finishes (closing early races an EOT into the input queue).
  const runPty = async (env = {}, answers = []) => {
    const { callLog, env: runEnv } = await prepareRun({ ...env, TEST_REDIRECT: "0" });
    const transcript = join(root, `pty-out-${runNumber}.log`);
    const feed = answers.map(answer => `/bin/echo ${shQuote(answer)}`).join("; ");
    const command =
      `{ /bin/sleep 0.4; ${feed}; /bin/sleep 2; } | ` +
      `/usr/bin/script -q /dev/null /bin/bash ${shQuote(driver)} > ${shQuote(transcript)} 2>&1`;
    await runProcess("/bin/sh", ["-c", command], runEnv, 15000);
    return { log: await readFile(callLog, "utf8"), transcript: await readFile(transcript, "utf8") };
  };

  return { root, home, mockbin, state, workdir, dockairBinary, driver, run, runPty };
}

function assertNoCall(log, name) {
  assert.ok(
    !log.includes(`\n${name}|`) && !log.startsWith(`${name}|`),
    `expected no ${name} call in:\n${log}`,
  );
}

function assertNoStart(log, name) {
  assert.ok(!log.includes(`${name}|start|`), `expected no ${name} start in:\n${log}`);
}

function ordered(log, ...needles) {
  let previous = -1;
  for (const needle of needles) {
    const at = log.indexOf(needle, previous + 1);
    assert.ok(at > previous, `expected ${JSON.stringify(needle)} after ${previous} in:\n${log}`);
    previous = at;
  }
}

// ---- Sourcing -----------------------------------------------------------

test("sourcing the helper has no top-level side effects", async t => {
  const f = await fixture(t);
  const log = await f.run({ TEST_ACTION: "source-only" });
  assert.equal(log, "sourced\n", "sourcing must only define functions and default variables");
});

// ---- Detection ----------------------------------------------------------

test("setup_detect reports Missing, Incompatible, Stopped and Ready prerequisites", async t => {
  // Nothing available at all.
  const bare = await fixture(t, { container: false, docker: false, make: false });
  let log = await bare.run({ TEST_ACTION: "detect" });
  assert.match(log, /build=0\/Missing/);
  assert.match(log, /runtime=0\/Missing/);
  assert.match(log, /docker=0\/Missing/);
  assert.ok(!log.includes("container|"), "no container probes when the CLI is absent");

  const f = await fixture(t);

  // Incompatible runtime version: no readiness probe may run.
  log = await f.run({
    TEST_ACTION: "detect",
    MOCK_CONTAINER_VERSION_OUTPUT: "container CLI version 1.6.2 (build: release)",
  });
  assert.match(log, /runtime=0\/Incompatible/);
  assert.match(log, /container_version=1\.6\.2/);
  assert.ok(!log.includes("container|system|status"), "status probe only after a compatible version");
  assert.ok(!log.includes("container|system|start"), "incompatible runtime must never be started");

  // Compatible but stopped.
  log = await f.run({
    TEST_ACTION: "detect",
    MOCK_CONTAINER_STATUS_OUTPUT: "FIELD              VALUE\nstatus              stopped\n",
  });
  assert.match(log, /runtime=0\/Stopped/);
  assert.ok(log.includes("container|system|status"));

  // Compatible and running; docker present.
  log = await f.run({ TEST_ACTION: "detect" });
  assert.match(log, /runtime=1\/Ready/);
  assert.match(log, /docker=1\/Ready/);

  // Docker present but broken.
  log = await f.run({ TEST_ACTION: "detect", MOCK_DOCKER_VERSION_EXIT: "1" });
  assert.match(log, /docker=0\/Incompatible/);
});

test("setup_detect accepts only Apple Container 1.7.x", async t => {
  const f = await fixture(t);
  for (const version of ["1.6.9", "1.8.0", "2.0.0", "1.7.1.2", "not a version"]) {
    const log = await f.run({
      TEST_ACTION: "detect",
      MOCK_CONTAINER_VERSION_OUTPUT: `container CLI version ${version} (build: release)`,
    });
    assert.match(log, /runtime=0\/Incompatible/, `version ${version} must be Incompatible`);
  }
  for (const version of ["1.7.0", "1.7.1", "1.7.10"]) {
    const log = await f.run({
      TEST_ACTION: "detect",
      MOCK_CONTAINER_VERSION_OUTPUT: `container CLI version ${version} (build: release)`,
    });
    assert.match(log, /runtime=1\/Ready/, `version ${version} must be Ready`);
    assert.ok(log.includes("container|system|status"), "compatible versions get a readiness probe");
  }
  // Version probe failure is Incompatible, never a crash.
  const log = await f.run({ TEST_ACTION: "detect", MOCK_CONTAINER_VERSION_EXIT: "1" });
  assert.match(log, /runtime=0\/Incompatible/);
});

test("setup_detect build toolchain: Swift 6.1 is Incompatible, 6.2 and 7 are Ready", async t => {
  const f = await fixture(t);
  const cases = [
    ["Apple Swift version 6.1 (swiftlang-6.1)", /build=0\/Incompatible/],
    ["Apple Swift version 6.2 (swiftlang-6.2)", /build=1\/Ready/],
    ["Apple Swift version 6.2.1 (swiftlang-6.2.1)", /build=1\/Ready/],
    ["Apple Swift version 7.0 (swiftlang-7.0)", /build=1\/Ready/],
    ["some compiler without a version", /build=0\/Incompatible/],
    // Real multiline "xcrun swift --version" output leads with the
    // swift-driver version (1.127); only the explicit "Swift version" token
    // is the Swift version.
    [
      "swift-driver version: 1.127 Apple Swift version 6.2 (swiftlang-6.2.0.12.3 clang-1700.0.13.5)\nTarget: arm64-apple-macosx15.0",
      /build=1\/Ready/,
    ],
    [
      "swift-driver version: 1.127 Apple Swift version 6.2.3 (swiftlang-6.2.3 clang-1700.0.13.3)\nTarget: arm64-apple-macosx15.0",
      /build=1\/Ready/,
    ],
    // Numeric versions without any "Swift version" token are no Swift match.
    ["swift-driver version: 1.127\nTarget: arm64-apple-macosx15.0", /build=0\/Incompatible/],
  ];
  for (const [output, expectation] of cases) {
    const log = await f.run({ TEST_ACTION: "detect", MOCK_SWIFT_OUTPUT: output });
    assert.match(log, expectation, `Swift output: ${output}`);
  }
  // The reported detail must name the Swift version, never the driver one.
  const real = await f.run({
    TEST_ACTION: "report",
    MOCK_SWIFT_OUTPUT:
      "swift-driver version: 1.127 Apple Swift version 6.2 (swiftlang-6.2.0.12.3 clang-1700.0.13.5)\nTarget: arm64-apple-macosx15.0",
  });
  assert.ok(real.includes("Swift 6.2 via xcrun"), `expected the Swift version in:\n${real}`);
  assert.ok(!real.includes("1.127"), "the swift-driver version must never be reported");
  // Missing make / xcrun are Missing, not a crash.
  const noMake = await fixture(t, { make: false });
  assert.match(await noMake.run({ TEST_ACTION: "detect" }), /build=0\/Missing/);
  const noXcrun = await fixture(t, { xcrun: false });
  assert.match(await noXcrun.run({ TEST_ACTION: "detect" }), /build=0\/Missing/);
});

test("runtime readiness validates the service's server.version, not just the CLI version", async t => {
  const f = await fixture(t);
  const runningWithServer = serverVersion =>
    statusTable([
      ["status", "running"],
      ["client.version", "1.7.1"],
      ["client.build", "release"],
      ["client.commit", "a15b460"],
      ["host.os", "Version 26.2 (Build 25C5350e)"],
      ["host.architecture", "arm64"],
      ["host.cpus", "10"],
      ["server.version", serverVersion],
      ["server.build", "release"],
      ["server.commit", "deadbeef"],
      ["server.appName", "container-apiserver"],
      ["paths.appRoot", "/Users/user/Library/Application Support/com.apple.container"],
      ["paths.installRoot", "/usr/local"],
      ["paths.logRoot", "/var/log/com.apple.container"],
      ["containers.total", "0"],
      ["containers.running", "0"],
      ["images.total", "0"],
    ]);

  // Real running output with a supported server version is Ready.
  let log = await f.run({ TEST_ACTION: "detect", MOCK_CONTAINER_STATUS_OUTPUT: runningWithServer("1.7.1") });
  assert.match(log, /runtime=1\/Ready/);

  // A mismatched server version is Incompatible, never Stopped.
  log = await f.run({ TEST_ACTION: "detect", MOCK_CONTAINER_STATUS_OUTPUT: runningWithServer("1.6.2") });
  assert.match(log, /runtime=0\/Incompatible/, "a 1.6.x service must be Incompatible");
  assert.ok(!log.includes("runtime=0\/Stopped"), "a version mismatch must never look like Stopped");

  // Running without any reported server version cannot be validated.
  log = await f.run({
    TEST_ACTION: "detect",
    MOCK_CONTAINER_STATUS_OUTPUT: statusTable([
      ["status", "running"],
      ["client.version", "1.7.1"],
      ["client.build", "release"],
      ["client.commit", "a15b460"],
    ]),
  });
  assert.match(log, /runtime=0\/Incompatible/);

  // A stopped service reports no server version and stays Stopped.
  log = await f.run({
    TEST_ACTION: "detect",
    MOCK_CONTAINER_STATUS_OUTPUT: statusTable([["status", "not running"]]),
  });
  assert.match(log, /runtime=0\/Stopped/);

  // prepare must never offer or run a service start for a mismatched server.
  log = await f.run({
    TEST_ACTION: "prepare",
    TEST_FROM_SOURCE: "0",
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_CONTAINER_STATUS_OUTPUT: runningWithServer("1.6.2"),
  });
  assert.ok(!log.includes("container|system|start"), "a mismatched service must never be started");
  assert.ok(!log.includes("Start the Apple Container service"), "no start offer for a mismatched service");
});

test("prebuilt installs skip every Xcode probe", async t => {
  const f = await fixture(t);
  const log = await f.run({ TEST_ACTION: "detect", TEST_FROM_SOURCE: "0" });
  assert.match(log, /build=1\/Ready/);
  assertNoCall(log, "make");
  assertNoCall(log, "xcrun");
  assertNoCall(log, "xcode-select");
});

test("DEVELOPER_DIR selection follows the Makefile", async t => {
  const f = await fixture(t);

  // Full Xcode directory wins when it exists.
  const fullXcode = join(f.root, "FullXcode.app", "Contents", "Developer");
  await mkdir(fullXcode, { recursive: true });
  let log = await f.run({ TEST_ACTION: "detect", TEST_XCODE_DEVELOPER: fullXcode });
  assert.ok(log.includes(`xcrun|DEVELOPER_DIR=${fullXcode}|swift|--version`), `log:\n${log}`);

  // No full Xcode: xcode-select -p decides.
  log = await f.run({ TEST_ACTION: "detect", TEST_XCODE_DEVELOPER: join(f.root, "absent") });
  assert.ok(
    log.includes("xcrun|DEVELOPER_DIR=/Library/Developer/CommandLineTools|swift|--version"),
    `log:\n${log}`,
  );
  assert.ok(log.includes("xcode-select|-p"));

  // A preset DEVELOPER_DIR is honored as-is (the Makefile uses ?=).
  log = await f.run({
    TEST_ACTION: "detect",
    TEST_XCODE_DEVELOPER: fullXcode,
    DEVELOPER_DIR: "/Custom/Developer",
  });
  assert.ok(log.includes("xcrun|DEVELOPER_DIR=/Custom/Developer|swift|--version"), `log:\n${log}`);
});

test("setup_ready succeeds only when build, runtime and Docker are all ready", async t => {
  const f = await fixture(t);
  const good = await f.run({ TEST_ACTION: "ready", TEST_FROM_SOURCE: "0" });
  assert.match(good, /ready_rc=0/);

  const noRuntime = await f.run({ TEST_ACTION: "ready", TEST_FROM_SOURCE: "0", MOCK_CONTAINER_VERSION_EXIT: "1" });
  assert.match(noRuntime, /ready_rc=1/);

  const noDocker = await f.run({ TEST_ACTION: "ready", TEST_FROM_SOURCE: "0", MOCK_DOCKER_VERSION_EXIT: "1" });
  assert.match(noDocker, /ready_rc=1/);

  const noBuild = await f.run({
    TEST_ACTION: "ready",
    TEST_FROM_SOURCE: "1",
    MOCK_SWIFT_OUTPUT: "Apple Swift version 6.1",
  });
  assert.match(noBuild, /ready_rc=1/);
});

test("setup_report prints actionable statuses and no environment values", async t => {
  const f = await fixture(t);
  // Stopped runtime: the actionable detail is the guarded start command.
  const log = await f.run({
    TEST_ACTION: "report",
    DOCKER_HOST: "unix://user:topsecret@nowhere",
    DOCKAIR_HOME: "/secret/home",
    DOCKAIR_CONTAINER: "/secret/container",
    MOCK_CONTAINER_STATUS_OUTPUT: "FIELD              VALUE\nstatus              stopped\n",
  });
  assert.match(log, /build toolchain:\s+(Ready|Missing|Incompatible)/);
  assert.match(log, /Apple Container:\s+Stopped/);
  assert.match(log, /Docker CLI:\s+(Ready|Missing|Incompatible)/);
  assert.ok(log.includes("container system start --disable-kernel-install --timeout 30"), "Stopped is actionable");
  assert.ok(!log.includes("topsecret"), "no secret-looking env values in the report");
  assert.ok(!log.includes("/secret/"), "no DOCKAIR_* values in the report");

  // Missing runtime: the actionable detail is the official releases page.
  const missing = await fixture(t, { container: false, docker: false });
  const missingLog = await missing.run({ TEST_ACTION: "report", TEST_FROM_SOURCE: "0" });
  assert.match(missingLog, /Apple Container:\s+Missing/);
  assert.match(missingLog, /Docker CLI:\s+Missing/);
  assert.ok(
    missingLog.includes("https://github.com/apple/container/releases/tag/1.7.1"),
    "Missing is actionable",
  );
});

// ---- setup_prepare ------------------------------------------------------

test("setup_prepare reports before any prompt and rechecks after approved fixes", async t => {
  // Docker starts absent so brew install can appear; runtime starts stopped;
  // the toolchain is bad. All three fixes are approved.
  const f = await fixture(t, { docker: false });
  const log = await f.run({
    TEST_ACTION: "prepare",
    TEST_FROM_SOURCE: "1",
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_CONTAINER_STATUS_OUTPUT: "FIELD              VALUE\nstatus              stopped\n",
    MOCK_SWIFT_OUTPUT: "Apple Swift version 6.1 (swiftlang-6.1)",
  });
  // detect+report strictly before the first prompt.
  ordered(log, "DockAir setup prerequisites:", "osascript|-|Start the Apple Container service|");
  // Approved runtime start, then a recheck of the runtime.
  ordered(
    log,
    "osascript|-|Start the Apple Container service|",
    "container|system|start|--disable-kernel-install|--timeout|30",
    "container|system|status",
  );
  // Approved brew install (which makes docker appear), then a recheck.
  ordered(log, "osascript|-|Install the Docker CLI|", "brew|install|docker", "docker|--version");
  // Approved Xcode page opening for the bad toolchain.
  ordered(log, "osascript|-|Xcode required|", "open|https://developer.apple.com/xcode/");
  // Final detect+report after all fixes.
  ordered(log, "open|https://developer.apple.com/xcode/", "DockAir setup prerequisites:", "prepare_rc=0");
  assert.ok(
    log.indexOf("DockAir setup prerequisites:") !== log.lastIndexOf("DockAir setup prerequisites:"),
    "expected a report before and after the fixes",
  );
});

test("setup_prepare with a missing runtime offers the releases page and nothing else", async t => {
  const f = await fixture(t, { container: false });
  const log = await f.run({ TEST_ACTION: "prepare", TEST_FROM_SOURCE: "0", MOCK_OSASCRIPT_ANSWER: "Yes" });
  ordered(
    log,
    "osascript|-|Apple Container 1.7.x required|",
    "open|https://github.com/apple/container/releases/tag/1.7.1",
    "prepare_rc=0",
  );
  assertNoCall(log, "brew");
  assert.ok(!log.includes("container|system|start"), "nothing may start an absent runtime");
});

test("setup_prepare declining every prompt performs no actions and still returns 0", async t => {
  const f = await fixture(t, { docker: false });
  const log = await f.run({
    TEST_ACTION: "prepare",
    TEST_FROM_SOURCE: "1",
    MOCK_OSASCRIPT_ANSWER: "No",
    MOCK_CONTAINER_STATUS_OUTPUT: "FIELD              VALUE\nstatus              stopped\n",
    MOCK_SWIFT_OUTPUT: "Apple Swift version 6.1",
  });
  assert.match(log, /prepare_rc=0/, "declining fixes must not fail setup_prepare");
  assertNoCall(log, "open");
  assertNoCall(log, "brew");
  assert.ok(!log.includes("container|system|start"), "declined runtime start must not run");
});

test("setup_prepare offers brew install only when brew exists", async t => {
  const f = await fixture(t, { brew: false, docker: false });
  const log = await f.run({ TEST_ACTION: "prepare", TEST_FROM_SOURCE: "0", MOCK_OSASCRIPT_ANSWER: "Yes" });
  assert.ok(!log.includes("Install the Docker CLI"), "no brew offer without brew");
  assertNoCall(log, "brew");
  assert.match(log, /Docker CLI:\s+Missing/, "report still explains what is missing");
});

test("the brew prompt states dependencies, downloads, a possible Homebrew update and no bootstrap", async t => {
  const f = await fixture(t, { docker: false });
  await f.run({ TEST_ACTION: "prepare", TEST_FROM_SOURCE: "0", MOCK_OSASCRIPT_ANSWER: "Yes" });
  let message = "";
  for (let n = 1; ; n += 1) {
    let data;
    try {
      data = await readFile(join(f.state, `osascript-args-${n}`), "utf8");
    } catch {
      break;
    }
    const parts = data.split("\0");
    if (parts[1] === "Install the Docker CLI") message = parts[2];
  }
  assert.ok(message, "the brew prompt must reach the dialog");
  assert.match(message, /brew install docker/);
  assert.match(message, /dependenc/i, "dependencies may be installed too");
  assert.match(message, /download/i, "Homebrew downloads from the network");
  assert.match(message, /update/i, "Homebrew may update itself");
  assert.match(message, /bootstrap/i, "say explicitly that Homebrew is never bootstrapped");
  assert.match(message, /sudo/);
  assert.ok(
    !message.includes("nothing else is installed"),
    "the prompt must not claim that nothing else is installed",
  );
});

test("a missing or failing open never claims the page was opened", async t => {
  // open exists but fails: report the failure and the URL, never "opened".
  let f = await fixture(t, { container: false });
  let log = await f.run({
    TEST_ACTION: "prepare",
    TEST_FROM_SOURCE: "0",
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_OPEN_EXIT: "1",
  });
  assert.ok(!log.includes("opened"), "an unsuccessful open must not claim opened");
  assert.ok(log.includes("could not open"), `expected a failure report in:\n${log}`);
  assert.ok(
    log.includes("https://github.com/apple/container/releases/tag/1.7.1"),
    "the URL must still be given for manual visits",
  );

  // open missing from PATH entirely.
  f = await fixture(t, { container: false, open: false });
  log = await f.run({ TEST_ACTION: "prepare", TEST_FROM_SOURCE: "0", MOCK_OSASCRIPT_ANSWER: "Yes" });
  assert.ok(!log.includes("opened"), "a missing open must not claim opened");
  assert.ok(log.includes("could not open"), `expected a failure report in:\n${log}`);
  assertNoCall(log, "open");

  // The same rule applies to the Xcode page.
  f = await fixture(t);
  log = await f.run({
    TEST_ACTION: "prepare",
    TEST_FROM_SOURCE: "1",
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_OPEN_EXIT: "1",
    MOCK_SWIFT_OUTPUT: "Apple Swift version 6.1 (swiftlang-6.1)",
  });
  assert.ok(!log.includes("opened"), "an unsuccessful open must not claim opened");
  assert.ok(log.includes("could not open"), `expected a failure report in:\n${log}`);
  assert.ok(log.includes("https://developer.apple.com/xcode/"), "the URL must still be given");
});

// ---- setup_confirm ------------------------------------------------------

test("noninteractive mode never dialogs, prompts or acts", async t => {
  const f = await fixture(t);
  let log = await f.run({ TEST_ACTION: "confirm", TEST_MODE: "noninteractive" });
  assert.match(log, /confirm_rc=1/);
  assertNoCall(log, "osascript");
  assertNoCall(log, "launchctl");

  log = await f.run({ TEST_ACTION: "prepare", TEST_MODE: "noninteractive", TEST_FROM_SOURCE: "1" });
  assert.match(log, /prepare_rc=0/);
  assertNoCall(log, "osascript");
  assertNoCall(log, "open");
  assertNoCall(log, "brew");
});

test("auto mode prompts only on a terminal and only without CI", async t => {
  const f = await fixture(t);

  // No terminal: no dialog at all.
  let log = await f.run({ TEST_ACTION: "confirm", TEST_MODE: "auto" });
  assert.match(log, /confirm_rc=1/);
  assertNoCall(log, "osascript");

  // Terminal but CI set: no dialog at all.
  let pty = await f.runPty({ TEST_ACTION: "confirm", TEST_MODE: "auto", CI: "1", TEST_TITLE: "title", TEST_MESSAGE: "message" }, ["yes"]);
  assert.match(pty.transcript, /confirm_rc=1/);
  assertNoCall(pty.log, "osascript");
  assert.ok(!pty.transcript.includes("[y/N]"), "no terminal prompt under CI");

  // Terminal and CI explicitly false: prompts (native dialog preferred).
  pty = await f.runPty(
    { TEST_ACTION: "confirm", TEST_MODE: "auto", CI: "false", TEST_TITLE: "title", TEST_MESSAGE: "message" },
    ["yes"],
  );
  assert.match(pty.transcript, /confirm_rc=0/);
  assert.ok(
    pty.log.split("\n").includes("osascript|-|title|message"),
    `expected a native dialog call in:\n${pty.log}`,
  );

  // Terminal and CI unset: prompts.
  pty = await f.runPty(
    { TEST_ACTION: "confirm", TEST_MODE: "auto", TEST_TITLE: "title", TEST_MESSAGE: "message" },
    ["yes"],
  );
  assert.match(pty.transcript, /confirm_rc=0/);
});

test("auto mode over SSH uses its terminal rather than the local desktop", async t => {
  const f = await fixture(t);
  const { transcript, log } = await f.runPty({
    TEST_ACTION: "confirm", TEST_MODE: "auto", CI: "false",
    SSH_CONNECTION: "127.0.0.1 1000 127.0.0.1 22",
    TEST_TITLE: "remote", TEST_MESSAGE: "terminal consent",
  }, ["yes"]);
  assert.match(transcript, /confirm_rc=0/);
  assertNoCall(log, "osascript");
  assertNoCall(log, "launchctl");
});

test("terminal mode prompts via /dev/tty and accepts only y and yes", async t => {
  const f = await fixture(t);
  const { transcript, log } = await f.runPty(
    { TEST_MODE: "terminal", TEST_ACTION: "confirm-seq", TEST_SEQ_COUNT: "7" },
    ["yes", "y", "no", "Yes", "YES", "", "yes please"],
  );
  assert.ok(transcript.includes("[y/N]"), "prompt must go to the terminal");
  assertNoCall(log, "osascript");
  assertNoCall(log, "launchctl");
  const expected = ["0", "0", "1", "1", "1", "1", "1"];
  expected.forEach((rc, index) => {
    assert.ok(
      transcript.includes(`confirm_rc_${index + 1}=${rc}`),
      `answer ${index + 1} should yield rc=${rc} in:\n${transcript}`,
    );
  });
});

test("terminal mode without a controlling terminal refuses", async t => {
  const f = await fixture(t);
  // A detached run has no /dev/tty, so the answer is No.
  const log = await f.run({ TEST_MODE: "terminal", TEST_ACTION: "confirm" });
  assert.match(log, /confirm_rc=1/);
  assertNoCall(log, "osascript");
});

test("native dialog passes title and prompt as argv to a static AppleScript", async t => {
  const f = await fixture(t);
  const title = 'evil " title; do shell script "touch /tmp/pwned"; «`id`»';
  const message = "prompt with $(dangerous) and 'quotes' and a\nnewline";
  const log = await f.run({
    TEST_ACTION: "confirm-twice",
    TEST_TITLE: title,
    TEST_MESSAGE: message,
    TEST_TITLE2: "second title",
    TEST_MESSAGE2: "second message",
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.match(log, /confirm_rc_1=0/);
  assert.match(log, /confirm_rc_2=0/);

  const args1 = await readFile(join(f.state, "osascript-args-1"), "utf8");
  assert.deepEqual(args1.split("\0").slice(0, 3), ["-", title, message], "argv must carry the strings verbatim");
  const args2 = await readFile(join(f.state, "osascript-args-2"), "utf8");
  assert.deepEqual(args2.split("\0").slice(0, 3), ["-", "second title", "second message"]);

  const script1 = await readFile(join(f.state, "osascript-script-1"), "utf8");
  const script2 = await readFile(join(f.state, "osascript-script-2"), "utf8");
  assert.equal(script1, script2, "the AppleScript must be static");
  assert.ok(script1.includes("on run argv"), "arguments are read from argv");
  assert.ok(script1.includes("display dialog"), "the dialog is displayed by the static script");
  assert.ok(script1.includes('default button "No" cancel button "No"'), "default and Cancel must refuse");
  assert.ok(script1.includes('giving up after 120'), "unattended native dialogs must expire");
  assert.ok(script1.includes('if gave up of reply then return "No"'), "timeout must refuse");
  assert.ok(!script1.includes("evil"), "title must never be interpolated into the script");
  assert.ok(!script1.includes("do shell script"), "prompt must never become script source");
  assert.ok(!script1.includes("dangerous"), "prompt must never be interpolated into the script");
});

test("native cancellation and failure are refusals with no second prompt", async t => {
  const f = await fixture(t);
  for (const mode of ["cancel", "fail"]) {
    // A pty terminal with a "yes" queued: a fallback prompt would approve the
    // action. A correct implementation refuses without re-asking.
    const { transcript, log } = await f.runPty(
      {
        TEST_MODE: "interactive",
        TEST_ACTION: "confirm",
        TEST_TITLE: "title",
        TEST_MESSAGE: "message",
        MOCK_OSASCRIPT_MODE: mode,
      },
      ["yes"],
    );
    assert.match(transcript, /confirm_rc=1/, `mode ${mode} must refuse`);
    assert.ok(!transcript.includes("[y/N]"), `mode ${mode} must never fall back to a terminal prompt`);
    const osascriptCalls = log.split("\n").filter(line => line.startsWith("osascript|")).length;
    assert.equal(osascriptCalls, 1, `mode ${mode} must prompt exactly once, got:\n${log}`);
  }
});

test("native-unavailable fallback prompts on the terminal only", async t => {
  const f = await fixture(t);
  // launchctl failing means the native dialog is unavailable.
  let pty = await f.runPty(
    {
      TEST_MODE: "interactive",
      TEST_ACTION: "confirm",
      TEST_TITLE: "title",
      TEST_MESSAGE: "message",
      MOCK_LAUNCHCTL_EXIT: "1",
    },
    ["y"],
  );
  assert.match(pty.transcript, /confirm_rc=0/);
  assert.ok(pty.transcript.includes("[y/N]"), "terminal fallback prompt");
  assertNoCall(pty.log, "osascript");

  pty = await f.runPty(
    {
      TEST_MODE: "interactive",
      TEST_ACTION: "confirm",
      TEST_TITLE: "title",
      TEST_MESSAGE: "message",
      MOCK_LAUNCHCTL_EXIT: "1",
    },
    ["n"],
  );
  assert.match(pty.transcript, /confirm_rc=1/);
});

// ---- setup_finish: PATH step -------------------------------------------

test("PATH block is shell-safe, byte-preserving, backed up and idempotent", async t => {
  const f = await fixture(t);
  const prefix = join(f.home, "pre'fix dir");
  const profile = join(f.home, ".zshrc");
  const original = "# foreign block\nexport FOREIGN=1\n# >>> other-tool >>>\nexport OTHER=1\n# <<< other-tool <<<\n";
  await writeFile(profile, original);

  const first = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: prefix,
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.match(first, /finish_rc=0/);
  assert.ok(first.includes("new terminal"), "explain that it applies to new terminals");
  assert.ok(first.includes("never sources your profile"), "explain that the profile is never sourced");

  const content = await readFile(profile, "utf8");
  assert.ok(content.startsWith(original), "existing bytes must be preserved exactly");
  assert.ok(content.includes("# >>> dockair setup: PATH >>>"));
  assert.equal(content.split("# >>> dockair setup: PATH >>>").length, 2, "exactly one marker block");
  assert.ok(content.includes("# >>> other-tool >>>"), "foreign blocks are never deleted");

  // The quoted line must work in a POSIX shell with spaces and apostrophes.
  const probe = execFileSync("/bin/sh", ["-c", `. "$1"; printf '%s' "$PATH"`, "sh", profile], {
    encoding: "utf8",
    env: { PATH: "/usr/bin:/bin", HOME: f.home },
  });
  assert.ok(
    probe.split(":").includes(join(prefix, "bin")),
    `quoted PATH export must resolve to ${join(prefix, "bin")}, got: ${probe}`,
  );

  // Backup is a unique, exact, private copy of the pre-edit profile; only
  // its path is printed so the user can find it.
  const backupMatch = first.match(/\(backup: ([^)]+)\)/);
  assert.ok(backupMatch, `expected the backup path in:\n${first}`);
  const backup = backupMatch[1];
  assert.ok(
    backup.startsWith(`${profile}.dockair-backup.`),
    `backup must be a unique sibling file of the profile: ${backup}`,
  );
  assert.equal(await readFile(backup, "utf8"), original, "backup must hold the exact original bytes");
  const mode = execFileSync("/usr/bin/stat", ["-f", "%Lp", backup], { encoding: "utf8" }).trim();
  assert.equal(mode, "600", "backup must be private");

  // Second run: still one block, the file is untouched, and no second backup.
  const second = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: prefix,
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(second.includes("already present"), "marker idempotency");
  assert.ok(!second.includes("setup: added"), "the exact block must never be reported as added again");
  const content2 = await readFile(profile, "utf8");
  assert.equal(content2, content, "second run must not rewrite the profile");
  const backups = (await readdir(f.home)).filter(name => name.startsWith(".zshrc.dockair-backup."));
  assert.deepEqual(
    backups,
    [backup.slice(backup.lastIndexOf("/") + 1)],
    "idempotent runs must not create another backup",
  );
});

test("profile backups never overwrite existing files or land inside directories", async t => {
  const original = "# keep me\n";

  // Sentinel regular file at the old fixed backup name: untouched.
  const f1 = await fixture(t);
  const profile1 = join(f1.home, ".zshrc");
  await writeFile(profile1, original);
  const sentinelFile = `${profile1}.dockair-backup`;
  await writeFile(sentinelFile, "SENTINEL-FILE\n");
  let log = await f1.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: join(f1.home, ".local"),
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("setup: added"), `expected an applied edit in:\n${log}`);
  assert.equal(await readFile(sentinelFile, "utf8"), "SENTINEL-FILE\n", "existing files must never be overwritten");
  const backup1 = log.match(/\(backup: ([^)]+)\)/)[1];
  assert.notEqual(backup1, sentinelFile, "the backup must not reuse an existing name");
  assert.equal(await readFile(backup1, "utf8"), original, "backup must hold the exact original bytes");

  // Sentinel directory at the fixed backup name: nothing may move into it.
  const f2 = await fixture(t);
  const profile2 = join(f2.home, ".zshrc");
  await writeFile(profile2, original);
  const sentinelDir = `${profile2}.dockair-backup`;
  await mkdir(sentinelDir);
  log = await f2.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: join(f2.home, ".local"),
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("setup: added"), `expected an applied edit in:\n${log}`);
  assert.deepEqual(await readdir(sentinelDir), [], "nothing may be moved into the directory");
  const backup2 = log.match(/\(backup: ([^)]+)\)/)[1];
  assert.equal(await readFile(backup2, "utf8"), original, "backup must hold the exact original bytes");
});

test("a failed profile edit keeps the backup and never claims success", async t => {
  const f = await fixture(t, { mvFails: true });
  const profile = join(f.home, ".zshrc");
  await writeFile(profile, "original\n");
  const log = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: join(f.home, ".local"),
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("could not edit"), `expected a failure report in:\n${log}`);
  assert.ok(!log.includes("setup: added"), "a failed edit must never claim added");
  assert.equal(await readFile(profile, "utf8"), "original\n", "the profile must be untouched on failure");
  // The private backup survives the failure.
  const names = (await readdir(f.home)).filter(name => name.startsWith(".zshrc.dockair-backup."));
  assert.equal(names.length, 1, `expected exactly one kept backup in:\n${(await readdir(f.home)).join(" ")}`);
  assert.equal(await readFile(join(f.home, names[0]), "utf8"), "original\n", "the backup must survive the failure");
  assert.ok(log.includes("mv|"), "the failure must come from the final rename");
  const mode = execFileSync("/usr/bin/stat", ["-f", "%Lp", join(f.home, names[0])], { encoding: "utf8" }).trim();
  assert.equal(mode, "600", "the backup must be private");
});

test("a conflicting or incomplete PATH marker is refused with manual guidance", async t => {
  for (const block of [
    // Incomplete: only the opening marker.
    "# >>> dockair setup: PATH >>>\n",
    // Wrong block: markers wrap a different bin directory.
    "# >>> dockair setup: PATH >>>\nexport PATH='/somewhere/else/bin':\"$PATH\"\n# <<< dockair setup: PATH <<<\n",
    // Mutated block: extra content inside the markers.
    null,
  ]) {
    const f = await fixture(t);
    const prefix = join(f.home, ".local");
    const bin = join(prefix, "bin");
    const profile = join(f.home, ".zshrc");
    const blockText =
      block ?? `# >>> dockair setup: PATH >>>\nexport PATH='${bin}':"$PATH"\nexport EXTRA=1\n# <<< dockair setup: PATH <<<\n`;
    await writeFile(profile, `# existing content\n${blockText}`);
    const before = await readFile(profile, "utf8");
    const log = await f.run({ TEST_ACTION: "finish", TEST_PREFIX: prefix, MOCK_OSASCRIPT_ANSWER: "Yes" });
    assert.ok(log.includes("refusing:"), `expected a refusal for block:\n${blockText}\nlog:\n${log}`);
    assert.ok(!log.includes("setup: added"), "a conflict must never be reported as added");
    assert.ok(log.includes("export PATH="), "manual guidance must include the exact export line");
    assert.equal(await readFile(profile, "utf8"), before, "a conflicting marker must never be edited");
  }
});

test("PATH step refuses symlinked profiles and symlinked HOME", async t => {
  const f = await fixture(t);

  // Symlinked profile.
  const target = join(f.home, "target-profile");
  await writeFile(target, "original\n");
  const profile = join(f.home, ".zshrc");
  await symlink(target, profile);
  let log = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: join(f.home, ".local"),
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("refusing:"), `expected a refusal in:\n${log}`);
  assert.equal(await readFile(target, "utf8"), "original\n", "refusal must not touch the symlink target");
  await unlink(profile);

  // Symlinked HOME.
  const realHome = join(f.root, "real-home");
  await mkdir(realHome, { recursive: true });
  const homeLink = join(f.root, "home-link");
  await symlink(realHome, homeLink);
  log = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: join(homeLink, ".local"),
    HOME: homeLink,
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("refusing:"), `expected a HOME refusal in:\n${log}`);
  await assert.rejects(readFile(join(realHome, ".zshrc"), "utf8"), /ENOENT/);
});

test("PATH step is skipped when the bin dir is already a PATH segment and for unsupported shells", async t => {
  const f = await fixture(t);
  const prefix = join(f.home, ".local");
  const bin = join(prefix, "bin");

  // Exact segment: no mutation, no prompt.
  let log = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: prefix,
    PATH: `${f.mockbin}:${bin}`,
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("already on PATH"), `expected an early skip in:\n${log}`);
  assert.ok(!log.includes("Add dockair to your PATH"), "no PATH prompt when already on PATH");
  await assert.rejects(readFile(join(f.home, ".zshrc"), "utf8"), /ENOENT/);

  // A prefix of a PATH segment is not a match: the offer must still happen.
  log = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: prefix,
    PATH: `${f.mockbin}:${bin}2`,
    MOCK_OSASCRIPT_ANSWER: "No",
  });
  assert.ok(log.includes("Add dockair to your PATH"), "near-miss PATH segments do not count");

  // Unsupported shell: guidance only, no prompt, no file.
  log = await f.run({
    TEST_ACTION: "finish",
    TEST_PREFIX: prefix,
    SHELL: "/usr/local/bin/fish",
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("unsupported shell"), `expected guidance in:\n${log}`);
  assert.ok(log.includes("export PATH="), "guidance must include the exact line");
  assert.ok(!log.includes("Add dockair to your PATH"), "no prompt for unsupported shells");
  await assert.rejects(readFile(join(f.home, ".zshrc"), "utf8"), /ENOENT/);
});

// ---- setup_finish: gateway step ----------------------------------------

test("gateway start is separately confirmed with explicit flags and no ambient DOCKAIR_*", async t => {
  const f = await fixture(t);
  const log = await f.run({
    TEST_ACTION: "finish",
    TEST_FROM_SOURCE: "0",
    MOCK_OSASCRIPT_ANSWER: "Yes",
    // Ambient values must not redirect anything.
    DOCKAIR_HOME: "/evil/home",
    DOCKAIR_SOCKET: "/evil/sock",
    DOCKAIR_CONTAINER: "/evil/container",
    DOCKAIR_INIT_IMAGE: "unapproved/init:latest",
    DOCKAIR_BUILDKIT_SOCKET: "/evil/buildkit.sock",
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`, // skip the PATH step
    SHELL: "/usr/local/bin/fish", // and the profile prompt entirely
  });
  assert.match(log, /finish_rc=0/);
  const expected =
    `dockair|start|--data-dir|${join(f.home, ".dockair")}|--socket|${join(f.home, ".dockair", "docker.sock")}` +
    `|--container-bin|${join(f.mockbin, "container")}|env:-----|`;
  assert.ok(log.includes(expected), `expected explicit start call in:\n${log}`);
  assert.ok(
    log.includes(
      `dockair|status|--data-dir|${join(f.home, ".dockair")}|--socket|${join(f.home, ".dockair", "docker.sock")}|env:-----|`,
    ),
    "the readiness probe must also be explicit",
  );
  ordered(log, "dockair|status|", expected);
  assert.ok(!log.includes("dockair|stop") && !log.includes("dockair|restart"), "no stop/restart by default");
});

test("gateway is skipped when already running, declined, or the runtime is not ready", async t => {
  const f = await fixture(t);
  const noPath = {
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`,
    SHELL: "/usr/local/bin/fish",
    TEST_FROM_SOURCE: "0",
  };

  // Already ready: no start.
  let log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_DOCKAIR_STATUS_EXIT: "0",
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("gateway already running"), `log:\n${log}`);
  assertNoStart(log, "dockair");

  // Declined: no start, and no readiness promise.
  log = await f.run({ TEST_ACTION: "finish", ...noPath, MOCK_OSASCRIPT_ANSWER: "No" });
  assert.ok(log.includes("gateway start declined"), `log:\n${log}`);
  assertNoStart(log, "dockair");
  assert.ok(!log.includes("gateway started"), "no readiness promise when declined");

  // Runtime not ready: no prompt at all.
  log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_CONTAINER_VERSION_EXIT: "1",
    MOCK_OSASCRIPT_ANSWER: "Yes",
  });
  assert.ok(log.includes("gateway not started"), `log:\n${log}`);
  assert.ok(!log.includes("Start the DockAir gateway"), "no prompt without a ready runtime");
  assertNoStart(log, "dockair");
});

// ---- setup_finish: Docker context step ---------------------------------

test("Docker context is created and selected only after exact approval", async t => {
  const f = await fixture(t);
  const noPath = {
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`,
    SHELL: "/usr/local/bin/fish",
    TEST_FROM_SOURCE: "0",
  };
  const socket = `unix://${join(f.home, ".dockair", "docker.sock")}`;

  // Approved: inspect, create, then use, in that order.
  let log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
  });
  ordered(
    log,
    "docker|--config|",
    "context|inspect|dockair|--format|",
    "context|create|dockair|--description|DockAir Swift gateway|--docker|",
    "context|use|dockair",
  );
  assert.ok(log.includes(`|--docker|host=${socket}|`), `created for the home socket in:\n${log}`);

  // Declined: zero context changes.
  log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "No",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
  });
  assert.ok(!log.includes("context|create|"), "decline means zero context changes");
  assert.ok(!log.includes("context|use|"), "decline means zero context changes");
  assert.ok(log.includes("nothing was created or changed"), `log:\n${log}`);
  assert.ok(log.includes("DOCKER_HOST or DOCKER_CONTEXT"), "explain environment overrides");
});

test("an existing foreign Docker context is never repointed and its endpoint is never printed", async t => {
  const f = await fixture(t);
  const noPath = {
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`,
    SHELL: "/usr/local/bin/fish",
    TEST_FROM_SOURCE: "0",
  };
  const log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
    MOCK_DOCKER_CONTEXT_HOST: "unix://user:secretpw@/var/run/docker.sock",
    MOCK_DOCKER_CONTEXT_STDERR: "Error: context inspect failed for unix://user:secretpw@host:2376?token=STDERRTOKEN",
  });
  assert.ok(!log.includes("context|create|"), "a mismatched endpoint must not be recreated");
  assert.ok(!log.includes("context|use|"), "a mismatched endpoint must not be selected");
  assert.ok(log.includes("left unchanged"), `expected a refusal to touch it in:\n${log}`);
  assert.ok(log.includes("points elsewhere"), `expected only a name-level notice in:\n${log}`);
  // The untrusted endpoint is never echoed: neither userinfo, nor query
  // tokens, nor raw CLI errors that may carry credentials.
  for (const secret of ["secretpw", "/var/run/docker.sock", "unix://", "STDERRTOKEN", "host:2376"]) {
    assert.ok(!log.includes(secret), `the untrusted endpoint must never be printed (found ${secret})`);
  }
  assert.ok(!log.includes("<redacted>"), "no partial endpoint either; only the context name is reported");

  // Query tokens alone (no userinfo) leak through userinfo-only redaction.
  const queryLog = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
    MOCK_DOCKER_CONTEXT_HOST: "tcp://example.invalid:2376?token=QUERYTOKEN",
  });
  assert.ok(queryLog.includes("left unchanged"), `expected a refusal to touch it in:\n${queryLog}`);
  assert.ok(!queryLog.includes("QUERYTOKEN"), "query tokens must never be printed");
  assert.ok(!queryLog.includes("example.invalid"), "the foreign host must never be printed");

  // A matching existing endpoint is selected but never re-created.
  const matching = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
    MOCK_DOCKER_CONTEXT_HOST: `unix://${join(f.home, ".dockair", "docker.sock")}`,
  });
  assert.ok(matching.includes("context|use|dockair"), `matching context is selected in:\n${matching}`);
  assert.ok(!matching.includes("context|create|"), "matching context is not re-created");
});

test("failing context commands report failure without raw CLI errors", async t => {
  const f = await fixture(t);
  const noPath = {
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`,
    SHELL: "/usr/local/bin/fish",
    TEST_FROM_SOURCE: "0",
  };
  const log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
    MOCK_DOCKER_CREATE_EXIT: "1",
    MOCK_DOCKER_CONTEXT_STDERR: "Error: refused endpoint tcp://user:secretpw@remote:2376?token=STDERRTOKEN",
  });
  assert.ok(log.includes("failed to create or select"), `expected a failure report in:\n${log}`);
  for (const secret of ["secretpw", "STDERRTOKEN", "remote:2376"]) {
    assert.ok(!log.includes(secret), `raw context errors must never reach the terminal (found ${secret})`);
  }
});

test("Docker context commands clear DOCKER_* and pass --config explicitly", async t => {
  const f = await fixture(t);
  const noPath = {
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`,
    SHELL: "/usr/local/bin/fish",
    TEST_FROM_SOURCE: "0",
  };
  const customConfig = join(f.root, "custom-docker-config");
  const log = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
    DOCKER_HOST: "tcp://user:topsecret@remote",
    DOCKER_CONTEXT: "elsewhere",
    DOCKER_CONFIG: customConfig,
    DOCKER_TLS_VERIFY: "1",
    DOCKER_CERT_PATH: "/private/certs",
    DOCKER_API_VERSION: "1.44",
  });
  const contextLines = log.split("\n").filter(line => line.startsWith("docker|") && line.includes("|context|"));
  assert.ok(contextLines.length >= 2, `expected context commands in:\n${log}`);
  for (const line of contextLines) {
    assert.ok(line.includes("|env:------|"), `all DOCKER_* must be cleared: ${line}`);
    assert.ok(line.includes(`--config|${customConfig}|`), `custom DOCKER_CONFIG must be preserved via --config: ${line}`);
  }
  for (const secret of ["topsecret", "/private/certs", "elsewhere", "remote"]) {
    assert.ok(!log.includes(secret), `no environment value may be echoed (found ${secret})`);
  }

  // Without DOCKER_CONFIG the default home config dir is used explicitly.
  const defaulted = await f.run({
    TEST_ACTION: "finish",
    ...noPath,
    MOCK_OSASCRIPT_ANSWER: "Yes",
    MOCK_DOCKAIR_STATUS_EXIT: "0",
  });
  const lines = defaulted.split("\n").filter(line => line.startsWith("docker|") && line.includes("|context|"));
  assert.ok(lines.length >= 2, `expected context commands in:\n${defaulted}`);
  for (const line of lines) {
    assert.ok(line.includes(`--config|${join(f.home, ".docker")}|`), `default --config missing: ${line}`);
    assert.ok(line.includes("|env:------|"), `all DOCKER_* must be cleared: ${line}`);
  }
});

test("noninteractive finish performs no mutations at all", async t => {
  const f = await fixture(t);
  const log = await f.run({
    TEST_ACTION: "finish",
    TEST_MODE: "noninteractive",
    TEST_FROM_SOURCE: "0",
    PATH: `${f.mockbin}:${join(f.home, ".local", "bin")}`,
  });
  assert.match(log, /finish_rc=0/);
  assertNoCall(log, "osascript");
  assertNoCall(log, "open");
  assert.ok(!log.includes("context|create|") && !log.includes("context|use|"), "no context changes");
  assertNoStart(log, "dockair");
  await assert.rejects(readFile(join(f.home, ".zshrc"), "utf8"), /ENOENT/);
});
