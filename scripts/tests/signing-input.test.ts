import { expect, test } from 'bun:test';
import { createHash } from 'node:crypto';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const scripts = fileURLToPath(new URL('../release/', import.meta.url));
const revision = 'a'.repeat(40);
const version = '0.27.0';
const env = { PATH: '/usr/bin:/bin' };

function isolated(run: (cwd: string) => void) {
  const cwd = mkdtempSync(join(tmpdir(), 'dockair-handoff-'));
  try { run(cwd); } finally { rmSync(cwd, { recursive: true, force: true }); }
}

// Each independent ZIP gets its own workspace and test. Starting Python for all five
// fixtures and eight validator calls in one test exceeded Bun's deadline on hosted macOS.
function signingFixture(cwd: string, entry: string) {
  const zip = join(cwd, 'signing.zip');
  const python = `import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as archive:
    archive.comment = sys.argv[2].encode('ascii')
    archive.writestr(sys.argv[3], b'fixture')`;
  const build = Bun.spawnSync(['python3', '-IB', '-c', python, zip, revision + ':' + version, entry], { env, cwd });
  expect(build.exitCode).toBe(0);
  const digest = createHash('sha256').update(readFileSync(zip)).digest('hex');
  function reject(message: string, commit = revision, tag = version, expectedDigest = digest) {
    const check = Bun.spawnSync(['python3', '-IB', join(scripts, 'signing-input.py'), 'unpack', zip, commit, tag, expectedDigest], { cwd, env });
    expect(check.exitCode).toBe(1);
    expect(check.stderr.toString()).toContain(message);
    expect(existsSync(join(cwd, 'bin'))).toBe(false);
  }
  return reject;
}

test('signing input rejects mismatched metadata and missing assets before extraction', () => isolated(cwd => {
  const reject = signingFixture(cwd, 'dockair');
  reject('digest mismatch', revision, version, 'b'.repeat(64));
  reject('revision or version mismatch', 'b'.repeat(40));
  reject('revision or version mismatch', revision, '0.27.1');
  reject('Incomplete signing input');
}));

for (const entry of ['licenses/third-party/../../file', '/tmp/outside', 'unlisted', 'licenses/third-party/a\\b']) {
  test(`signing input rejects entry before extraction: ${entry}`, () => isolated(cwd => {
    const reject = signingFixture(cwd, entry);
    reject('Unexpected signing input entry');
  }));
}

test('developer-id verification rejects the unsigned filename before opening payloads', () => isolated(cwd => {
  for (const name of ['SHA256SUMS', `DockAir-${version}-macos-arm64.tar.gz`, `DockAir-${version}-macos-arm64-unsigned.pkg`]) {
    writeFileSync(join(cwd, name), 'fixture');
  }
  const check = Bun.spawnSync(['/bin/bash', join(scripts, 'verify-downloaded.sh'), version, cwd], {
    env: { ...env, EXPECTED_SIGNING: 'developer-id' }, cwd,
  });
  expect(check.exitCode).not.toBe(0);
  expect(check.stderr.toString()).toContain('Unexpected installer signing mode');
}));

test('signing rejects a different installer team before keychain creation', () => isolated(cwd => {
  const check = Bun.spawnSync(['/bin/bash', join(scripts, 'signed-package.sh'), version, cwd], {
    env: {
      ...env, APPLE_TEAM_ID: 'AAAAAAAAAA', APPLE_APPLICATION_IDENTITY: 'Developer ID Application: Test (AAAAAAAAAA)',
      APPLE_INSTALLER_IDENTITY: 'Developer ID Installer: Test (BBBBBBBBBB)', APPLE_CERTIFICATES_P12_BASE64: 'invalid',
      APPLE_CERTIFICATES_PASSWORD: 'fixture', APPLE_ID: 'fixture', APPLE_APP_PASSWORD: 'fixture',
    }, cwd,
  });
  expect(check.exitCode).not.toBe(0);
  expect(check.stderr.toString()).toContain('matching Developer ID Installer');
}));
