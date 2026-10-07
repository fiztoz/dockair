import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { copyFileSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const source = dirname(fileURLToPath(import.meta.url));
const project = process.argv[2] ?? `dockair-development-${randomBytes(5).toString('hex')}`;
assert.match(project, /^dockair-[a-z0-9-]+$/);
const workspace = mkdtempSync(join(tmpdir(), 'dockair-development-'));
for (const file of ['compose.yaml', 'Dockerfile', 'app.py', 'message.txt']) {
  copyFileSync(join(source, file), join(workspace, file));
}
const compose = ['compose', '-p', project, '-f', join(workspace, 'compose.yaml')];
function call(args) {
  return execFileSync('docker', [...compose, ...args], {
    encoding: 'utf8', timeout: 240_000, maxBuffer: 16 * 1024 * 1024,
    env: { ...process.env, DOCKER_BUILDKIT: '1' },
  }).trim();
}
function endpoint() {
  const address = call(['port', 'app', '8080']);
  assert.match(address, /^127\.0\.0\.1:[0-9]+$/);
  return `http://${address}`;
}
async function request(url, method = 'GET') {
  const response = await fetch(url, { method, signal: AbortSignal.timeout(10_000) });
  assert.equal(response.status, 200, await response.clone().text());
  return response.json();
}
try {
  call(['up', '-d', '--build', '--wait', '--wait-timeout', '60']);
  let url = endpoint();
  assert.deepEqual(await request(url), { message: 'development-ready', visits: 0 });
  assert.deepEqual(await request(`${url}/visits`, 'POST'), { visits: 1 });
  writeFileSync(join(workspace, 'message.txt'), 'workspace-edit-ok\n');
  assert.deepEqual(await request(url), { message: 'workspace-edit-ok', visits: 1 });
  const originalApp = call(['ps', '-q', 'app']);
  call(['up', '-d', '--force-recreate', '--no-deps', '--wait', '--wait-timeout', '60', 'app']);
  assert.notEqual(call(['ps', '-q', 'app']), originalApp);
  url = endpoint();
  assert.deepEqual(await request(url), { message: 'workspace-edit-ok', visits: 1 });
  const originalDatabase = call(['ps', '-q', 'db']);
  call(['down', '--timeout', '1']);
  call(['up', '-d', '--wait', '--wait-timeout', '60']);
  assert.notEqual(call(['ps', '-q', 'db']), originalDatabase);
  assert.deepEqual(await request(endpoint()), { message: 'workspace-edit-ok', visits: 1 });
  console.log('compose-development-ok: build, database DNS, published HTTP, host edits, app recreation and database persistence');
} catch (error) {
  try { console.error(call(['logs', '--no-color'])); } catch {}
  throw error;
} finally {
  try {
    call(['down', '--timeout', '1', '--volumes', '--rmi', 'local']);
  } finally {
    rmSync(workspace, { recursive: true, force: true });
  }
}
