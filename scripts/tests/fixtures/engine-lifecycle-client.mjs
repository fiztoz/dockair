// Real CLI against a disposable fixture gateway, not a user's Docker context.
import { execFileSync } from 'node:child_process';
import assert from 'node:assert/strict';
const [socket, docker] = process.argv.slice(2);
assert.ok(socket?.startsWith('/') && docker?.startsWith('/'));
function cli(...args) {
  return execFileSync(docker, ['--host', `unix://${socket}`, ...args], { encoding: 'utf8', timeout: 10000 }).trim();
}
const id = cli('create', '--pull=never', '--name', 'evt-first', '--label', 'team=ci', 'alpine:3.21', 'true');
cli('rename', id, 'evt-second');
cli('start', id);
assert.equal(cli('wait', id), '0');
cli('export', id);
const image = cli('commit', id, 'evt-result:v1');
cli('rm', id);
const repo = '127.0.0.1:5000/dockair-evidence', target = `${repo}:unique-v1`;
cli('tag', 'evt-result:v1', target);
cli('push', target);
cli('pull', target);
let until = new Date(Date.now() + 100).toISOString();
function events(...filters) {
  const rows = cli('events', '--since', '1', '--until', until, '--format', '{{json .}}', ...filters.flatMap(f => ['--filter', f]));
  return rows.split('\n').filter(Boolean).map(JSON.parse);
}
const all = events();
for (const e of all) {
  assert.ok(Number.isFinite(e.timeNano) && Number.isFinite(e.time) && e.time > 0);
  assert.equal(e.scope, 'local');
}
const containers = all.filter(e => e.Type === 'container');
assert.deepEqual(containers.map(e => e.Action), ['create','rename','start','die','export','commit','destroy']);
for (const e of containers) {
  assert.equal(e.Actor.ID, id);
  assert.equal(e.Actor.Attributes.name, e.Action === 'create' ? 'evt-first' : 'evt-second');
  assert.equal(e.Actor.Attributes.team, 'ci');
  assert.equal(e.Actor.Attributes.image, 'alpine:3.21');
}
assert.equal(containers[1].Actor.Attributes.oldName, '/evt-first');
assert.equal(containers[3].Actor.Attributes.exitCode, '0');
assert.equal(containers[5].Actor.Attributes.imageID, image);
assert.equal(containers[5].Actor.Attributes.imageRef, 'evt-result:v1');
assert.deepEqual(events('type=container','image=alpine:3.21'), containers);
assert.deepEqual(events('event=export'), containers.filter(e => e.Action === 'export'));
const projection = all.map(e => ({ type:e.Type, action:e.Action, id:e.Actor.ID === id ? '<container>' : e.Actor.ID === image ? '<image>' : e.Actor.ID,
  attributes:Object.fromEntries(Object.entries(e.Actor.Attributes).map(([k,v]) => [k, v === image ? '<image>' : v])) }));
console.log('comparison-projection ' + JSON.stringify(projection));
const transfers = all.filter(e => ['tag','push','pull'].includes(e.Action) && (e.Actor.ID === target || e.Actor.Attributes.name === target));
assert.deepEqual(transfers.map(e => [e.Action,e.Actor.ID,e.Actor.Attributes.name,e.Actor.Attributes.team]), [
  ['tag',image,target,'ci'], ['push',target,repo,'ci'], ['pull',target,repo,'ci'],
]);
assert.deepEqual(events(`image=${repo}`, 'type=image'), transfers);
assert.deepEqual(events(`image=${target}`, 'event=tag'), [transfers[0]]);

// The same alias can select two historical image IDs. The fixture deliberately
// leaves the moving alias's metadata pointing at the base when first tagging it.
const alias = `${repo}:moving`;
const base = cli('image', 'inspect', '--format', '{{.Id}}', 'alpine:3.21');
assert.notEqual(base, image);
cli('tag', 'evt-result:v1', alias);
cli('tag', 'alpine:3.21', alias);
const rejected = '127.0.0.1:5000/rejected:v1';
assert.throws(() => cli('tag', 'alpine:3.21', rejected), /fixture image tag failure/);
assert.throws(() => cli('push', rejected), /fixture push failure/);
assert.throws(() => cli('pull', rejected), /fixture pull failure/);
until = new Date(Date.now() + 100).toISOString();
const moving = events(`image=${alias}`, 'event=tag');
assert.deepEqual(moving.map(e => e.Actor.ID), [image, base]);
assert.deepEqual(moving[0].Actor.Attributes, {name: alias}); // mismatched metadata isn't attached
assert.deepEqual(events(`image=${base}`, 'event=tag'), [moving[1]]);
assert.deepEqual(events(`image=${rejected}`, 'type=image'), []);
