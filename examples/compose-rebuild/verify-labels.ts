import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { writeFile } from 'node:fs/promises';
import { isAbsolute, join } from 'node:path';
import { promisify } from 'node:util';
import { assertDockairStatus } from '../compose-watch/verify-lib.mjs';
import { prepareRebuildCheckout, privateEnvironment, validateRoot } from './verify';

const [binary, ...extra] = process.argv.slice(2);
assert.ok(binary && isAbsolute(binary));
const root = validateRoot(process.env, extra);
const socket = join(root, 'docker.sock');
await assertDockairStatus({ socket, dataDir: join(root, 'state') });
const identity = prepareRebuildCheckout(root);
const { owner, project, image } = identity;
const cwd = join(root, 'work');
const execute = promisify(execFile);
const env = privateEnvironment(process.env, root, identity);
const command = async (bin: string, args: string[]) =>
  (await execute(bin, args, { cwd, env, timeout: 120_000, maxBuffer: 512 * 1024 })).stdout.trim();
const options = ['compose', '--socket', socket, '-p', project, '-f', join(cwd, 'compose.yaml')];
const docker = (...args: string[]) => command('docker', args);
const compose = (...args: string[]) => command(binary, [...options, ...args]);
const inspect = async (kind: string, name: string) => JSON.parse(await docker(kind, 'inspect', name))[0];
const label = 'com.dockair.tests.compose-rebuild.owner';
const selector = ['--filter', 'label=' + label + '=' + owner];
const serviceNames = ['app', 'cache', 'db'].map(s => project + '-' + s + '-1');
const networkName = project + '_default';
const volumeNames = ['cache-data', 'db-data'].map(v => project + '_' + v);

async function listed(kind: string, format: string, expected: string[]) {
  const output = await docker(kind, 'ls', ...(kind === 'container' ? ['--all'] : []), ...selector, '--format', format);
  assert.deepEqual(output.split('\n').filter(Boolean).sort(), [...expected].sort());
}

async function verifyStack() {
  await listed('container', '{{.Names}}', serviceNames);
  await listed('network', '{{.Name}}', [networkName]);
  await listed('volume', '{{.Name}}', volumeNames);
  const workloads = await Promise.all(serviceNames.map(name => inspect('container', name)));
  for (const item of workloads) {
    assert.equal(item.Config.Labels[label], owner);
    assert.equal(item.Config.Labels['com.dockair.compose.project'], project);
    assert.equal(item.State.Health.Status, 'healthy');
  }
  for (const [kind, name] of [['network', networkName], ...volumeNames.map(v => ['volume', v])]) {
    const item = await inspect(kind, name);
    assert.equal(item.Labels[label], owner);
    assert.equal(item.Labels['com.dockair.compose.project'], project);
  }
  const [binding] = workloads[0].NetworkSettings.Ports['8000/tcp'];
  assert.equal(binding.HostIp, '127.0.0.1');
  const reply = await fetch('http://127.0.0.1:' + binding.HostPort, { signal: AbortSignal.timeout(5000) });
  assert.equal(reply.status, 200);
  assert.equal((await reply.text()).trim(), 'before-rebuild');
  return workloads.map(item => item.Id as string);
}

try {
  await compose('up', '-d', '--build', '--wait');
  assert.equal((await inspect('image', image)).Config.Labels[label], owner);
  const first = await verifyStack();
  await compose('exec', '-T', 'db', 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-c',
    "CREATE TABLE label_proof AS SELECT 'intact' AS value");
  assert.equal(await compose('exec', '-T', 'cache', 'redis-cli', 'SET', 'label_proof', 'intact'), 'OK');
  await compose('up', '-d', '--no-build', '--wait');
  assert.deepEqual(await verifyStack(), first);

  const revision = 'org.example.revision';
  const overlay = join(cwd, 'label-edit.yaml');
  const applyOverlay = () => command(binary, [...options, '-f', overlay, 'up', '-d', '--no-build', '--wait']);
  await writeFile(overlay, 'volumes:\n  db-data:\n    labels:\n      ' + revision + ': changed\n', { flag: 'wx' });
  await assert.rejects(applyOverlay, /labels have changed/);
  assert.deepEqual(await verifyStack(), first);
  await writeFile(overlay, 'services:\n  app:\n    labels:\n      ' + revision + ': changed\n');
  await applyOverlay();
  const replaced = await verifyStack();
  assert.notEqual(replaced[0], first[0]);
  assert.deepEqual(replaced.slice(1), first.slice(1));
  assert.equal((await inspect('container', replaced[0])).Config.Labels[revision], 'changed');
  assert.equal(await compose('exec', '-T', 'db', 'psql', '-U', 'postgres', '-Atc', 'SELECT value FROM label_proof'), 'intact');
  assert.equal(await compose('exec', '-T', 'cache', 'redis-cli', 'GET', 'label_proof'), 'intact');
  console.log('Docker label filters found three healthy services, one bridge and two volumes. A volume label conflict preserved both stores. Editing an app label replaced only the app.');
} finally {
  await compose('down', '--volumes');
}
await listed('container', '{{.Names}}', []);
await listed('network', '{{.Name}}', []);
await listed('volume', '{{.Name}}', []);
console.log('compose-resource-labels-ok');
