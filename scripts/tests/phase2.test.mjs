import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { chmod, mkdir, mkdtemp, readFile, readdir, readlink, rm, stat, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "./test-harness.mjs";

// Offline proof of `scripts/verify-phase2.sh`: the real script and the real
// `verify-native.sh` run, but `xcrun`, `docker`, `docker-compose`, `node` and the
// Apple runtime are stubs. No native VM, image, network, service or package
// operation is reachable from these tests.

const projectRoot = fileURLToPath(new URL("../../", import.meta.url));
const script = join(projectRoot, "scripts/verify-phase2.sh");
const defaultInit = "ghcr.io/apple/containerization/vminit:0.54.0";

const expectedFilters = [
  "nativePhase2ProfilePreflight",
  "nativeSupervisionAndCompose",
  "nativeServiceDNSAndCompose",
  "nativeMultipleNetworksAndCompose",
  "nativeGatewayRestartRecovery",
  "nativeServiceDNSResolverFileRecovery",
  "nativeDockerLinuxVolumes",
  "nativeComposeWatch",
  "nativePublishedPortSurvivesOtherNetworkLifecycle",
  "nativeArchiveOwnershipKeepsIncomingIDsWithoutConfiguredUser",
  "nativeArchiveOwnershipOverridesIncomingIDsWithConfiguredNumericUser",
  "nativeArchiveOwnershipResolvesNamedUserFromWorkloadPasswd",
  "nativeArchiveOwnershipReadsStoppedTargetPasswdNotHelperImage",
  "nativeArchiveOwnershipLeavesExistingDestinationParentAlone",
  "nativeComposeStack",
  "nativeAnchoredDefaultNetworkPreservesDNSAndPublishedPort",
  "nativePhase2ProfilePostflight",
];

const systemTools = [
  "bash",
  "mktemp",
  "chmod",
  "mkdir",
  "rm",
  "ln",
  "dirname",
  "cat",
  "cp",
  "stat",
  "sort",
  "python3",
];

function systemPath(name) {
  const result = spawnSync("/bin/sh", ["-c", `command -v ${name}`], { encoding: "utf8" });
  const path = result.stdout.trim();
  assert.ok(path, `test host is missing ${name}`);
  return path;
}

const resolvedTools = new Map(systemTools.map(tool => [tool, systemPath(tool)]));

/** A minimal PATH: only the utilities the script and its stub xcrun call. */
async function makeToolchain(directory, { docker = true, compose = true, node = true, python3 = true } = {}) {
  await mkdir(directory, { recursive: true });
  for (const [name, target] of resolvedTools) {
    if (name === "python3" && !python3) continue;
    await symlink(target, join(directory, name));
  }
  if (node) {
    await writeTool(
      join(directory, "node"),
      `#!/bin/sh
if [ "$1" = "-p" ]; then
  version="\${FAKE_NODE_VERSION:-26.4.0}"
  printf '%s\\n' "\${version%%.*}"
  exit 0
fi
printf 'node %s\\n' "$*" >>"\${CAPTURE_DIR:?}/tools.log"
exit 0
`,
    );
  }
  if (docker) {
    await writeTool(
      join(directory, "docker"),
      `#!/bin/sh
printf 'docker %s\\n' "$*" >>"\${CAPTURE_DIR:?}/tools.log"
exit 0
`,
    );
  }
  if (compose) {
    await writeTool(
      join(directory, "docker-compose"),
      `#!/bin/sh
printf 'docker-compose %s\\n' "$*" >>"\${CAPTURE_DIR:?}/tools.log"
exit 0
`,
    );
  }
  return directory;
}

async function writeTool(path, body) {
  await writeFile(path, body);
  await chmod(path, 0o755);
}

/**
 * Counts passes, records each filter/env/Docker config, and can fail a pass.
 *
 * The stub also owns the two meta artifacts the script relies on: the preflight
 * baseline and the postflight receipt. They are written by a pass that exited 0,
 * so a test can skip either one to model a profile that only *looked* green.
 *
 * It also writes the per-case report Swift would write. A report is the only
 * proof that a pass executed its case, so one knob per property lets a test make
 * a pass exit 0 with a report that proves nothing, a report about another case,
 * no report at all, or a stale report left over from an earlier pass.
 */
async function writeXcrun(directory) {
  await writeTool(
    join(directory, "xcrun"),
    `#!/bin/sh
# An unset knob is simply off; this stub is not the script under test.
set +u
: "\${CAPTURE_DIR:?}"
count=$(/bin/cat "$CAPTURE_DIR/count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s' "$count" >"$CAPTURE_DIR/count"
printf '%s\\n' "$*" >>"$CAPTURE_DIR/filters.log"
/usr/bin/env | /usr/bin/sort >"$CAPTURE_DIR/env-$count.txt"
/usr/bin/stat -f '%Lp' "$DOCKAIR_PHASE2_ROOT" >"$CAPTURE_DIR/mode-$count.txt"
/bin/cat "$DOCKAIR_PHASE2_ROOT/marker.json" >"$CAPTURE_DIR/marker-$count.json"
/bin/cp -R "$DOCKER_CONFIG" "$CAPTURE_DIR/config-$count"

# A pass is active from entry to exit, and the next pass records whatever it
# still finds running. Postflight must never see the failed case here.
/bin/mkdir -p "$CAPTURE_DIR/active"
/bin/ls "$CAPTURE_DIR/active" >"$CAPTURE_DIR/active-before-$count.txt"
: >"$CAPTURE_DIR/active/$count"
trap '/bin/rm -f "$CAPTURE_DIR/active/$count"' EXIT

stage="\${DOCKAIR_PHASE2_STAGE:-}"
if [ -n "\${SLOW_FILTER:-}" ]; then
  case "$*" in
    *"$SLOW_FILTER"*) : >"$CAPTURE_DIR/slow"; /bin/sleep 0.5 ;;
  esac
fi
status=0
if [ -n "\${STOP_FILTER:-}" ]; then
  case "$*" in
    *"$STOP_FILTER"*) status=1 ;;
  esac
fi
if [ "$stage" = preflight ] && [ "$status" = 0 ] && [ -z "\${SKIP_BASELINE:-}" ]; then
  printf '{"version":1,"containers":{},"networks":[],"volumes":[],"images":[]}\\n' >"$DOCKAIR_PHASE2_ROOT/baseline.json"
  /bin/chmod 600 "$DOCKAIR_PHASE2_ROOT/baseline.json"
fi
if [ "$stage" = preflight ] && [ -n "$SEED_STALE_LABEL" ]; then
  # A report left over from an earlier pass. The script has to remove it before
  # the case that must prove itself with a fresh one.
  /bin/mkdir -p "$DOCKAIR_PHASE2_ROOT/xunit"
  printf '<testsuites><testsuite name="TestResults" errors="0" tests="1" failures="0" skipped="0" time="0.001"><testcase classname="DockAirCoreTests" name="%s()" time="0.001" /></testsuite></testsuites>\n' \
    "$SEED_STALE_LABEL" >"$DOCKAIR_PHASE2_ROOT/xunit/$SEED_STALE_LABEL.xml"
  /bin/cp "$DOCKAIR_PHASE2_ROOT/xunit/$SEED_STALE_LABEL.xml" \
    "$DOCKAIR_PHASE2_ROOT/xunit/$SEED_STALE_LABEL-swift-testing.xml"
fi
if [ "$stage" = postflight ] && [ "$status" = 0 ]; then
  if [ -n "\${POSTFLIGHT_STATUS:-}" ]; then
    status="\${POSTFLIGHT_STATUS}"
  elif [ -z "\${SKIP_RECEIPT:-}" ]; then
    printf '{"kind":"dockair-phase2-profile-postflight","version":1,"result":"unchanged"}\\n' >"$DOCKAIR_PHASE2_ROOT/postflight-receipt.json"
    /bin/chmod 600 "$DOCKAIR_PHASE2_ROOT/postflight-receipt.json"
  fi
fi

# The report is the only proof that a pass executed the case it selected, so a
# pass that exits 0 writes one next to the base path the script asked for. Every
# knob below changes exactly one property of that report, so each regression test
# names the property it is about.
report_base="$DOCKAIR_PHASE2_XUNIT"
if [ -n "$report_base" ]; then
  case "$*" in
    *--xunit-output*) ;;
    *) printf 'stub xcrun was not given --xunit-output\n' >&2; exit 9 ;;
  esac
fi
if [ -n "$report_base" ] && [ "$status" = 0 ]; then
  report_label=$(/usr/bin/basename "$report_base" .xml)
  # Swift 6.4 reports under the Swift Testing name and never the base name, so
  # reading the base name has to be exercised separately.
  report_target="$(/usr/bin/dirname "$report_base")/$report_label-swift-testing.xml"
  report_head='<?xml version="1.0" encoding="UTF-8"?><testsuites>'
  report_attrs='errors="0" tests="1" failures="0" skipped="0"'
  report_body="<testcase classname='DockAirCoreTests' name='$report_label()' time='0.001' />"
  if [ "$ZERO_REPORT_FILTER" = "$report_label" ]; then
    report_attrs='errors="0" tests="0" failures="0" skipped="0"'
    report_body=''
  elif [ "$SKIPPED_REPORT_FILTER" = "$report_label" ]; then
    # The shape Swift writes for a case its own trait disabled.
    report_attrs='errors="0" tests="0" failures="0" skipped="1"'
    report_body="<testcase classname='DockAirCoreTests' name='$report_label()' ><skipped /></testcase>"
  elif [ "$WRONG_CASE_REPORT_FILTER" = "$report_label" ]; then
    report_body="<testcase classname='DockAirCoreTests' name='someOtherCase()' time='0.001' />"
  elif [ "$EXTRA_REPORT_FILTER" = "$report_label" ]; then
    report_attrs='errors="0" tests="2" failures="0" skipped="0"'
    report_body="<testcase classname='DockAirCoreTests' name='$report_label()' time='0.001' /><testcase classname='DockAirCoreTests' name='someOtherCase()' time='0.001' />"
  elif [ "$FAILURE_REPORT_FILTER" = "$report_label" ]; then
    report_attrs='errors="0" tests="1" failures="1" skipped="0"'
    report_body="<testcase classname='DockAirCoreTests' name='$report_label()' time='0.001'><failure message='stub' /></testcase>"
  elif [ "$BASE_ONLY_REPORT_FILTER" = "$report_label" ]; then
    report_target="$report_base"
  fi
  if [ "$MALFORMED_REPORT_FILTER" = "$report_label" ]; then
    printf '<?xml version="1.0" encoding="UTF-8"?><testsuites><testsuite name="TestResults" tests="1">\n' >"$report_target"
  elif [ "$NO_REPORT_FILTER" != "$report_label" ]; then
    printf '%s<testsuite name="TestResults" %s time="0.001">%s</testsuite></testsuites>\n' \
      "$report_head" "$report_attrs" "$report_body" >"$report_target"
  fi
fi
exit "$status"
`,
  );
}

async function writeRuntimeStub(path) {
  await writeTool(
    path,
    `#!/bin/sh
printf 'container %s\\n' "$*" >>"\${CAPTURE_DIR:?}/tools.log"
exit 0
`,
  );
}

function runScript(env, target = script) {
  return new Promise((resolve, reject) => {
    const child = spawn(target, [], {
      cwd: projectRoot,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", chunk => (stdout += chunk));
    child.stderr.on("data", chunk => (stderr += chunk));
    child.on("error", reject);
    child.on("close", code => resolve({ code, stdout, stderr }));
  });
}

/** Private workspace for one script run: PATH stubs, captures and a TMPDIR. */
async function makeWorkspace(after, options = {}) {
  const base = await mkdtemp(join(tmpdir(), "dockair-phase2-test-"));
  after(() => rm(base, { recursive: true, force: true }));
  const bin = join(base, "bin");
  await makeToolchain(bin, options);
  await writeXcrun(bin);
  const capture = join(base, "capture");
  await mkdir(capture);
  const profileTmp = join(base, "tmp");
  await mkdir(profileTmp);
  const runtime = join(base, "container-runtime");
  await writeRuntimeStub(runtime);
  const home = join(base, "home");
  await mkdir(home);
  return { base, bin, capture, profileTmp, runtime, home };
}

function baseEnv(workspace, overrides = {}) {
  return {
    PATH: workspace.bin,
    HOME: workspace.home,
    TMPDIR: workspace.profileTmp,
    CAPTURE_DIR: workspace.capture,
    FAKE_NODE_VERSION: "26.4.0",
    DOCKAIR_TEST_RUNTIME: workspace.runtime,
    ...overrides,
  };
}

/** The exact argument vector each pass handed to `xcrun` (via verify-native). */
async function passArguments(capture) {
  const path = join(capture, "filters.log");
  if (!existsSync(path)) return [];
  const text = await readFile(path, "utf8");
  return text.trim().split("\n").filter(Boolean);
}

/** The `--filter` value of every pass, in the order they ran. */
async function filters(capture) {
  return (await passArguments(capture)).map(line => {
    const match = line.match(/--filter (\S+)/);
    assert.ok(match, `a pass ran without a filter: ${line}`);
    return match[1];
  });
}

async function envOf(capture, index) {
  const text = await readFile(join(capture, `env-${index}.txt`), "utf8");
  const values = new Map();
  for (const line of text.split("\n")) {
    const separator = line.indexOf("=");
    if (separator > 0) values.set(line.slice(0, separator), line.slice(separator + 1));
  }
  return values;
}

function rootOf(env) {
  const root = env.get("DOCKAIR_PHASE2_ROOT");
  assert.ok(root, "the pass did not receive a profile root");
  return root;
}

/** Which other passes were still running when pass `index` started. */
async function activeBefore(capture, index) {
  return (await readFile(join(capture, `active-before-${index}.txt`), "utf8")).trim();
}

/** Every probe the profile made stays read-only: no pull, build, prune or reset. */
async function assertOnlyReadOnlyProbes(capture) {
  const tools = (await readFile(join(capture, "tools.log"), "utf8")).trim().split("\n").filter(Boolean);
  assert.ok(tools.length > 0);
  for (const line of tools) {
    assert.match(line, /^(docker --version|docker-compose version)$/);
  }
}

/**
 * The private root the script kept for investigation: still 0700, holding only
 * its own metadata, the preflight baseline and the per-case report directory, and
 * no receipt, because a receipt would claim a verified match. Shared native
 * resources are never inspected here.
 */
async function retainedRoot(workspace, { receipt = false } = {}) {
  const roots = await readdir(workspace.profileTmp);
  assert.equal(roots.length, 1, "the private root was not preserved");
  const root = join(workspace.profileTmp, roots[0]);
  assert.equal((await stat(root)).mode & 0o777, 0o700, "the preserved root is not private");
  const expected = ["baseline.json", "docker-config", "marker.json", "xunit"];
  // A pass can write its receipt and still fail to prove anything about its own
  // case, so the two are asserted separately.
  if (receipt) expected.push("postflight-receipt.json");
  assert.deepEqual((await readdir(root)).sort(), expected.sort());
  assert.equal((await stat(join(root, "xunit"))).mode & 0o777, 0o700, "the report directory is not private");
  assert.equal((await stat(join(root, "baseline.json"))).mode & 0o777, 0o600);
  assert.deepEqual(JSON.parse(await readFile(join(root, "baseline.json"), "utf8")), {
    version: 1,
    containers: {},
    networks: [],
    volumes: [],
    images: [],
  });
  const receiptPath = join(root, "postflight-receipt.json");
  if (receipt) {
    // The guard did write its own receipt; it just could not prove it ran.
    assert.equal((await stat(receiptPath)).mode & 0o777, 0o600);
  } else {
    assert.equal(existsSync(receiptPath), false, "an unverified run wrote a receipt");
  }
  return root;
}

const forbiddenGates = [
  "DOCKAIR_TEST_BUILD",
  "DOCKAIR_TEST_STRESS",
  "DOCKAIR_TEST_RETAG",
  "DOCKAIR_TEST_DEVCONTAINERS",
  "DOCKAIR_TEST_TESTCONTAINERS",
];

test(
  "phase2 runs the named cases in order with exactly their gates",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(baseEnv(workspace));
    assert.equal(result.code, 0, result.stderr);
    assert.deepEqual(await filters(workspace.capture), expectedFilters);

    assert.deepEqual(await readdir(workspace.profileTmp), [], "profile root was not removed");
    const argumentsList = await passArguments(workspace.capture);
    assert.equal(argumentsList.length, expectedFilters.length);

    for (let index = 1; index <= expectedFilters.length; index += 1) {
      const env = await envOf(workspace.capture, index);
      const root = rootOf(env);
      assert.equal(env.get("DOCKER_CONFIG"), `${root}/docker-config`);
      assert.equal(env.get("DOCKAIR_TEST_RUNTIME"), workspace.runtime);
      assert.equal(env.get("DOCKAIR_INIT_IMAGE"), defaultInit);
      // One fresh report base per case, named after the case it must prove, and
      // handed to the pass so verify-native can ask Swift for the report.
      const reportBase = `${root}/xunit/${expectedFilters[index - 1]}.xml`;
      assert.equal(env.get("DOCKAIR_PHASE2_XUNIT"), reportBase);
      assert.ok(
        argumentsList[index - 1].endsWith(`--xunit-output ${reportBase}`),
        `pass ${index} did not ask Swift for a report: ${argumentsList[index - 1]}`,
      );
      for (const gate of forbiddenGates) {
        assert.equal(env.has(gate), false, `${gate} leaked into ${expectedFilters[index - 1]}`);
      }
      const metaIndex = index - 1;
      const expectedStage = metaIndex === 0 ? "preflight" : metaIndex === expectedFilters.length - 1 ? "postflight" : undefined;
      assert.equal(env.get("DOCKAIR_PHASE2_STAGE"), expectedStage);
      assert.equal(env.has("DOCKAIR_TEST_COMPOSE_WATCH"), metaIndex === 7);
      assert.equal(env.has("DOCKAIR_TEST_PHASE2_NETWORK"), metaIndex === 8);
      assert.equal(env.has("DOCKAIR_TEST_ARCHIVE_OWNERSHIP"), metaIndex >= 9 && metaIndex <= 13);
      assert.equal(env.has("DOCKAIR_TEST_COMPOSE_STACK"), metaIndex === 14);
      assert.equal(env.has("DOCKAIR_TEST_DEFAULT_ANCHOR"), metaIndex === 15);

      assert.equal((await readFile(join(workspace.capture, `mode-${index}.txt`), "utf8")).trim(), "700");
      const marker = JSON.parse(await readFile(join(workspace.capture, `marker-${index}.json`), "utf8"));
      assert.equal(marker.kind, "dockair-phase2-profile");
      const config = JSON.parse(
        await readFile(join(workspace.capture, `config-${index}`, "config.json"), "utf8"),
      );
      assert.deepEqual(config, {});
      assert.equal(
        await readlink(join(workspace.capture, `config-${index}`, "cli-plugins", "docker-compose")),
        join(workspace.bin, "docker-compose"),
      );
      // Passes are strictly sequential, and the failing case is reaped before the
      // guard; the failure tests below assert that explicitly.
      assert.equal(await activeBefore(workspace.capture, index), "", `pass ${index} overlapped another pass`);
    }

    // Every probe is read-only: no pull, build, prune, service start or reset.
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

test(
  "phase2 clears caller flags, keeps explicit selections and never reads the caller config",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const callerConfig = join(workspace.base, "caller-docker");
    await mkdir(join(callerConfig, "cli-plugins"), { recursive: true });
    const secretConfig = '{"auths":{"registry.invalid":{"auth":"SECRET_LEAK"}}}';
    await writeFile(join(callerConfig, "config.json"), secretConfig);
    await writeFile(join(callerConfig, "cli-plugins", "docker-compose"), "caller-plugin");

    const result = await runScript(
      baseEnv(workspace, {
        DOCKER_CONFIG: callerConfig,
        DOCKER_HOST: "unix:///caller.sock",
        DOCKER_BUILDKIT: "1",
        COMPOSE_FILE: "/caller/compose.yaml",
        BUILDX_BAKE_ENTITLEMENTS_FS: "1",
        DOCKAIR_TEST_BUILD: "1",
        DOCKAIR_TEST_STRESS: "1",
        DOCKAIR_INIT_IMAGE: "custom/init:1",
        // A caller-chosen report location would be a caller-chosen place for the
        // script to remove and write files. It is always recomputed.
        DOCKAIR_PHASE2_XUNIT: "/caller/selected-report.xml",
      }),
    );
    assert.equal(result.code, 0, result.stderr);
    assert.deepEqual(await filters(workspace.capture), expectedFilters);

    for (let index = 1; index <= expectedFilters.length; index += 1) {
      const env = await envOf(workspace.capture, index);
      assert.equal(env.get("DOCKER_CONFIG"), `${rootOf(env)}/docker-config`);
      assert.equal(env.get("DOCKAIR_INIT_IMAGE"), "custom/init:1");
      assert.equal(
        env.get("DOCKAIR_PHASE2_XUNIT"),
        `${rootOf(env)}/xunit/${expectedFilters[index - 1]}.xml`,
      );
      for (const name of ["DOCKER_HOST", "DOCKER_BUILDKIT", "COMPOSE_FILE", "BUILDX_BAKE_ENTITLEMENTS_FS"]) {
        assert.equal(env.has(name), false, `${name} leaked into pass ${index}`);
      }
      const privateConfig = await readFile(
        join(workspace.capture, `config-${index}`, "config.json"),
        "utf8",
      );
      assert.deepEqual(JSON.parse(privateConfig), {});
      assert.equal(privateConfig.includes("SECRET_LEAK"), false);
    }
    assert.equal(await readFile(join(callerConfig, "config.json"), "utf8"), secretConfig);
  },
  30_000,
);

test(
  "phase2 still runs the read-only postflight after the first failing pass",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(
      baseEnv(workspace, { STOP_FILTER: "nativeServiceDNSAndCompose" }),
    );
    // The failing case's own status, not the guard's, and no retry of any case.
    assert.equal(result.code, 1, result.stderr);
    assert.deepEqual(await filters(workspace.capture), [
      ...expectedFilters.slice(0, 3),
      "nativePhase2ProfilePostflight",
    ]);
    // The failed pass was fully reaped before the guard started.
    const guardIndex = 4;
    assert.equal(await activeBefore(workspace.capture, guardIndex), "");
    // A receipt-verified postflight cleans the root even though the case failed.
    assert.deepEqual(await readdir(workspace.profileTmp), []);
    assert.match(result.stderr, /postflight verified the native inventory/);
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

test(
  "phase2 keeps the private root and the original status when the postflight sees drift",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(
      baseEnv(workspace, { STOP_FILTER: "nativeGatewayRestartRecovery", POSTFLIGHT_STATUS: "1" }),
    );
    assert.equal(result.code, 1, "the first failing case must keep its own status");
    assert.deepEqual(await filters(workspace.capture), [
      ...expectedFilters.slice(0, 5),
      "nativePhase2ProfilePostflight",
    ]);
    await retainedRoot(workspace);
    assert.match(result.stderr, /kept .*\(private, 0700\)/);
    // Drift never turns into cleanup of shared native resources.
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

test(
  "phase2 keeps the private root when the postflight cannot run",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(
      baseEnv(workspace, { STOP_FILTER: "nativeDockerLinuxVolumes", POSTFLIGHT_STATUS: "3" }),
    );
    assert.equal(result.code, 1, "an unavailable guard must not replace the original status");
    await retainedRoot(workspace);
    assert.match(result.stderr, /could not verify the native inventory \(status 3\)/);
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

test(
  "phase2 does not re-run the guard when the guard itself is the failing pass",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(
      baseEnv(workspace, { STOP_FILTER: "nativePhase2ProfilePostflight" }),
    );
    assert.equal(result.code, 1, "the guard's own status is the reported one");
    // Exactly one postflight, and no second guard run from the failure path.
    assert.deepEqual(await filters(workspace.capture), expectedFilters);
    await retainedRoot(workspace);
    assert.match(result.stderr, /kept .*\(private, 0700\)/);
  },
  30_000,
);

test(
  "phase2 rejects a preflight that exits 0 without recording a baseline",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(baseEnv(workspace, { SKIP_BASELINE: "1" }));
    assert.notEqual(result.code, 0);
    assert.deepEqual(await filters(workspace.capture), ["nativePhase2ProfilePreflight"]);
    assert.match(result.stderr, /without recording its baseline/);
    // No baseline means no evidence, so there is nothing worth keeping.
    assert.deepEqual(await readdir(workspace.profileTmp), []);
  },
  30_000,
);

test(
  "phase2 rejects a postflight that exits 0 without recording a receipt",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(baseEnv(workspace, { SKIP_RECEIPT: "1" }));
    assert.notEqual(result.code, 0, "a passing filter is not proof of preservation");
    assert.deepEqual(await filters(workspace.capture), expectedFilters);
    assert.match(result.stderr, /without recording a receipt/);
    // Unverified preservation keeps the baseline for investigation.
    await retainedRoot(workspace);
  },
  30_000,
);

test(
  "phase2 rejects a receipt-less postflight that ran after a failing case",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(
      baseEnv(workspace, { STOP_FILTER: "nativeComposeWatch", SKIP_RECEIPT: "1" }),
    );
    assert.equal(result.code, 1, "the first failing case must keep its own status");
    assert.deepEqual(await filters(workspace.capture), [
      ...expectedFilters.slice(0, 8),
      "nativePhase2ProfilePostflight",
    ]);
    assert.match(result.stderr, /wrote no receipt; preservation is unverified/);
    await retainedRoot(workspace);
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

test(
  "phase2 refuses to run when a required prerequisite is missing",
  async ({ after }) => {
    const cases = [
      { options: { node: false }, env: {}, message: "Node.js 26 is required" },
      { options: {}, env: { FAKE_NODE_VERSION: "24.9.0" }, message: "Node.js 26 is required" },
      { options: { docker: false }, env: {}, message: "Docker CLI is required" },
      { options: { compose: false }, env: {}, message: "Docker Compose is required" },
      { options: { python3: false }, env: {}, message: "Python 3 is required to prove each case ran" },
      {
        options: {},
        env: { DOCKAIR_TEST_RUNTIME: "/nonexistent/container" },
        message: "DOCKAIR_TEST_RUNTIME must name an executable",
      },
    ];
    for (const scenario of cases) {
      const workspace = await makeWorkspace(after, scenario.options);
      const result = await runScript(baseEnv(workspace, scenario.env));
      assert.notEqual(result.code, 0);
      assert.match(result.stderr, new RegExp(scenario.message.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")));
      assert.deepEqual(await filters(workspace.capture), []);
      assert.deepEqual(await readdir(workspace.profileTmp), [], "a refused run created a profile root");
    }
  },
  30_000,
);
test(
  "phase2 keeps its evidence and starts no new pass when it is interrupted mid-case",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const child = spawn(script, [], {
      cwd: projectRoot,
      env: baseEnv(workspace, { SLOW_FILTER: "nativeServiceDNSAndCompose" }),
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", chunk => (stderr += chunk));
    // Interrupt only once the slow case is genuinely executing.
    const deadline = Date.now() + 15_000;
    while (!existsSync(join(workspace.capture, "slow")) && Date.now() < deadline) {
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    assert.ok(existsSync(join(workspace.capture, "slow")), "the slow case never started");
    child.kill("SIGTERM");
    const code = await new Promise((resolve, reject) => {
      child.on("error", reject);
      child.on("close", resolve);
    });
    assert.notEqual(code, 0);
    assert.match(stderr, /interrupted; no further pass was started/);
    // The interrupted case was the last thing to run: no guard, no cleanup pass.
    assert.deepEqual(await filters(workspace.capture), expectedFilters.slice(0, 3));
    // Its evidence survives at 0700 instead of being reclaimed unverified.
    await retainedRoot(workspace);
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

// The case that is made to prove nothing below. It is the fifth pass, so a
// failure there also proves no later case was started.
const proofTarget = "nativeGatewayRestartRecovery";
const proofTargetIndex = expectedFilters.indexOf(proofTarget) + 1;
const guardOnly = [...expectedFilters.slice(0, proofTargetIndex), "nativePhase2ProfilePostflight"];

/**
 * A pass that exits 0 has not proved anything yet: Swift reports a filter that
 * matched no case as a warning with an empty report, and a trait-disabled case as
 * skipped. Every one of those reports must fail the pass, stop the profile before
 * the next case, and still let the read-only guard run.
 */
test(
  "phase2 fails a pass whose report does not prove its case ran and passed",
  async ({ after }) => {
    const scenarios = [
      { knob: "ZERO_REPORT_FILTER", reason: /zero test cases were reported/ },
      { knob: "SKIPPED_REPORT_FILTER", reason: /the selected case did not pass/ },
      { knob: "FAILURE_REPORT_FILTER", reason: /the selected case did not pass/ },
      { knob: "WRONG_CASE_REPORT_FILTER", reason: /not the selected case/ },
      { knob: "EXTRA_REPORT_FILTER", reason: /more than one test case was reported/ },
      { knob: "MALFORMED_REPORT_FILTER", reason: /malformed XML/ },
      { knob: "NO_REPORT_FILTER", reason: /no report was written for the selected case/ },
    ];
    for (const scenario of scenarios) {
      const workspace = await makeWorkspace(after);
      const result = await runScript(baseEnv(workspace, { [scenario.knob]: proofTarget }));
      assert.notEqual(result.code, 0, `${scenario.knob} was accepted as proof`);
      assert.match(result.stderr, /exited 0 without proof that it ran and passed/, scenario.knob);
      assert.match(result.stderr, scenario.reason, scenario.knob);
      // Fail fast: the case failed, so no later case was started, and the guard
      // still ran because the preflight had recorded a baseline.
      assert.deepEqual(await filters(workspace.capture), guardOnly, scenario.knob);
      assert.match(result.stderr, /postflight verified the native inventory/, scenario.knob);
      // The failing case's own status, and a guard-verified match, so nothing
      // needs to be kept for investigation.
      assert.equal(result.code, 1, scenario.knob);
      assert.deepEqual(await readdir(workspace.profileTmp), [], `${scenario.knob} left a root behind`);
      await assertOnlyReadOnlyProbes(workspace.capture);
    }
  },
  120_000,
);

test(
  "phase2 never accepts a report left behind by an earlier pass",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    // The preflight pass leaves a valid report for the later case; that case's own
    // pass then writes nothing.
    const result = await runScript(
      baseEnv(workspace, { SEED_STALE_LABEL: proofTarget, NO_REPORT_FILTER: proofTarget }),
    );
    assert.equal(result.code, 1, result.stderr);
    assert.match(result.stderr, /no report was written for the selected case/);
    assert.deepEqual(await filters(workspace.capture), guardOnly);
    await assertOnlyReadOnlyProbes(workspace.capture);
  },
  30_000,
);

test(
  "phase2 accepts the report Swift writes under the base name",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const result = await runScript(baseEnv(workspace, { BASE_ONLY_REPORT_FILTER: "nativeComposeWatch" }));
    assert.equal(result.code, 0, result.stderr);
    assert.deepEqual(await filters(workspace.capture), expectedFilters);
    assert.deepEqual(await readdir(workspace.profileTmp), []);
  },
  30_000,
);

test(
  "phase2 keeps the root when the guard's own report proves nothing",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    // Every case passes and the guard writes its receipt, but its report never
    // showed that the guard itself ran. A receipt is not a substitute for proof.
    const result = await runScript(
      baseEnv(workspace, { NO_REPORT_FILTER: "nativePhase2ProfilePostflight" }),
    );
    assert.notEqual(result.code, 0, "an unproven guard was accepted");
    assert.deepEqual(await filters(workspace.capture), expectedFilters);
    assert.match(result.stderr, /nativePhase2ProfilePostflight exited 0 without proof/);
    await retainedRoot(workspace, { receipt: true });
  },
  30_000,
);

test(
  "verify-native only asks for a report when the profile asks for one",
  async ({ after }) => {
    const workspace = await makeWorkspace(after);
    const env = {
      PATH: workspace.bin,
      HOME: workspace.home,
      TMPDIR: workspace.profileTmp,
      CAPTURE_DIR: workspace.capture,
      DOCKAIR_TEST_RUNTIME: workspace.runtime,
      FILTER: "nativeSomeCase",
    };
    const plain = await runScript(env, join(projectRoot, "scripts/verify-native.sh"));
    assert.equal(plain.code, 0, plain.stderr);
    assert.deepEqual(await passArguments(workspace.capture), ["swift test -j 8 --filter nativeSomeCase"]);

    await rm(join(workspace.capture, "filters.log"));
    const reportBase = join(workspace.base, "report.xml");
    const withReport = await runScript(
      { ...env, DOCKAIR_PHASE2_XUNIT: reportBase },
      join(projectRoot, "scripts/verify-native.sh"),
    );
    assert.equal(withReport.code, 0, withReport.stderr);
    assert.deepEqual(await passArguments(workspace.capture), [
      `swift test -j 8 --filter nativeSomeCase --xunit-output ${reportBase}`,
    ]);

    // The stress pass keeps its own selection and writes no report.
    await rm(join(workspace.capture, "filters.log"));
    const stressEnv = { ...env, DOCKAIR_TEST_STRESS: "1" };
    delete stressEnv.FILTER;
    const stress = await runScript(stressEnv, join(projectRoot, "scripts/verify-native.sh"));
    assert.equal(stress.code, 0, stress.stderr);
    assert.deepEqual(await passArguments(workspace.capture), [
      "swift test -j 8 --filter native --skip nativeConcurrentShortRuns",
      "swift test -j 8 --filter nativeConcurrentShortRuns",
    ]);
  },
  30_000,
);
