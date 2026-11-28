import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { copyFileSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const managed = process.argv[3] === '--dockair';
const source = dirname(fileURLToPath(import.meta.url));
const project = process.argv[2] ?? `dockair-development-${randomBytes(5).toString('hex')}`;
assert.match(project, /^dockair-[a-z0-9-]+$/);
const workspace = mkdtempSync(join(tmpdir(), 'dockair-development-'));
for (const file of ['compose.yaml', 'Dockerfile', 'app.py', 'message.txt']) {
  copyFileSync(join(source, file), join(workspace, file));
}
const compose = ['compose', '-p', project, '-f', join(workspace, 'compose.yaml')];
const commandOptions = {
  encoding: 'utf8', timeout: 240_000, maxBuffer: 16 * 1024 * 1024,
  env: { ...process.env, DOCKER_BUILDKIT: '1' },
};
function docker(args) {
  return execFileSync('docker', args, commandOptions).trim();
}
function call(args) {
  return docker([...compose, ...args]);
}
function lifecycle(args) {
  if (!managed) return call(args);
  const socket = process.env.DOCKER_HOST;
  assert.ok(socket?.startsWith('unix://'), 'managed fixture requires a private Docker socket');
  return execFileSync(process.env.DOCKAIR_TEST_BINARY, ['compose', '--socket', socket.slice(7), ...compose.slice(1), ...args],
    commandOptions).trim();
}
function endpoint() {
  const address = managed ? docker(['port', project + '-app-1', '8080/tcp']) : call(['port', 'app', '8080']);
  assert.match(address, /^127\.0\.0\.1:[0-9]+$/);
  return `http://${address}`;
}
async function request(url, method = 'GET') {
  const response = await fetch(url, { method, signal: AbortSignal.timeout(10_000) });
  assert.equal(response.status, 200, await response.clone().text());
  return response.json();
}
try {
  lifecycle(['up', '-d', '--build', '--wait', ...(managed ? [] : ['--wait-timeout', '60'])]);
  let url = endpoint();
  assert.deepEqual(await request(url), { message: 'development-ready', visits: 0 });
  assert.deepEqual(await request(`${url}/visits`, 'POST'), { visits: 1 });
  writeFileSync(join(workspace, 'message.txt'), 'workspace-edit-ok\n');
  assert.deepEqual(await request(url), { message: 'workspace-edit-ok', visits: 1 });
  let originalVolume;
  let backing;
  const db = project + '-db-1';
  const volume = project + '_database';
  const databaseID = () => managed ? JSON.parse(docker(['inspect', db]))[0].Id : call(['ps', '-q', 'db']);
  const originalDatabase = databaseID();
  const composeFile = join(workspace, 'compose.yaml');
  const original = readFileSync(composeFile, 'utf8');
  if (managed) {
    originalVolume = JSON.parse(docker(['volume', 'inspect', volume]))[0];
    assert.deepEqual(originalVolume.Options, { type: 'ext4', size: '1G' });
    backing = originalVolume.Mountpoint;
    // The ext4 formatter adds journal and filesystem metadata to the requested usable capacity.
    const bytes = statSync(backing).size;
    assert.ok(bytes >= 1024 ** 3 && bytes < 2 * 1024 ** 3, 'expected a 1 GiB volume plus formatter overhead');
    const changed = original.replace('size: 1G', 'size: 2G');
    assert.notEqual(changed, original);
    writeFileSync(composeFile, changed);
    assert.throws(() => lifecycle(['up', '-d', '--wait']), /driver options have changed/);
    assert.equal(databaseID(), originalDatabase);
    assert.deepEqual(await request(url), { message: 'workspace-edit-ok', visits: 1 });
    // Teardown must still be permitted with the changed file; it retains the existing data by default.
    lifecycle(['down']);
    assert.deepEqual(JSON.parse(docker(['volume', 'inspect', volume]))[0], originalVolume);
    writeFileSync(composeFile, original);
  } else {
    const originalApp = call(['ps', '-q', 'app']);
    call(['up', '-d', '--force-recreate', '--no-deps', '--wait', '--wait-timeout', '60', 'app']);
    assert.notEqual(call(['ps', '-q', 'app']), originalApp);
    url = endpoint();
    assert.deepEqual(await request(url), { message: 'workspace-edit-ok', visits: 1 });
    call(['down', '--timeout', '1']);
  }
  lifecycle(['up', '-d', '--wait', ...(managed ? [] : ['--wait-timeout', '60'])]);
  assert.notEqual(databaseID(), originalDatabase);
  assert.deepEqual(await request(endpoint()), { message: 'workspace-edit-ok', visits: 1 });
  if (managed) {
    assert.deepEqual(JSON.parse(docker(['volume', 'inspect', volume]))[0], originalVolume);
    assert.equal(docker(['exec', db, 'psql', '-U', 'dockair', '-d', 'development', '-Atc', 'SELECT total FROM visits WHERE id=1']), '1');
    lifecycle(['down', '--volumes']);
    assert.equal(existsSync(backing), false);
    assert.throws(() => docker(['volume', 'inspect', volume]), /no such volume|not found/i);
    console.log('dockair-compose-development-ok: 1 GiB ext4, HTTP write and SQL read across down/up, option drift refused, down -v removed disk');
  } else {
    console.log('compose-development-ok: build, database DNS, published HTTP, host edits, app recreation and database persistence');
  }
} catch (error) {
  try { console.error(managed ? docker(['logs', project + '-app-1']) : call(['logs', '--no-color'])); } catch {}
  throw error;
} finally {
  try {
    lifecycle(managed ? ['down', '--volumes'] : ['down', '--timeout', '1', '--volumes', '--rmi', 'local']);
  } finally {
    rmSync(workspace, { recursive: true, force: true });
  }
}
