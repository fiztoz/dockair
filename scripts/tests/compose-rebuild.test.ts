import { describe, expect, test } from 'bun:test';
import { chmodSync, existsSync, lstatSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createServer } from 'node:net';
import { imageOwned, newIdentity, sanitizedEnvironment } from '../../examples/compose-rebuild/guardrails';
import { childRunner, privateEnvironment, validateRoot, verify, watchFailure, type Runner } from '../../examples/compose-rebuild/verify';

describe('compose rebuild offline guardrails', () => {
  test('recognizes only exact Compose watch failure markers', () => {
    expect(watchFailure('prefix Build failed. Error: detail')).toBe('Build failed. Error:');
    expect(watchFailure('Failed to recreate and restart service(s) after update. Error: detail')).toBe('Failed to recreate and restart service(s) after update. Error:');
    expect(watchFailure('Build failed: Error: or Failed to recreate service')).toBeUndefined();
  });
  test('persists a bounded private watch log and detects a live failure', async () => {
    const root = mkdtempSync(join(tmpdir(), 'rebuild-watch-'));
    try {
      mkdirSync(join(root, 'work'));
      writeFileSync(join(root, 'docker'), '#!/bin/sh\necho "Watch enabled"\necho "Build failed. Error: details" >&2\nwhile :; do sleep 0.1; done\n', { mode: 0o755 });
      const watch = childRunner(root, { PATH: `${root}:/bin:/usr/bin` }, new AbortController().signal).watch(['watch']);
      try {
        const deadline = Date.now() + 3000;
        while (!readFileSync(join(root, 'watch.log'), 'utf8').includes('Build failed. Error:') && Date.now() < deadline) await new Promise(resolve => setTimeout(resolve, 20));
        expect(() => watch.assertAlive()).toThrow('Build failed. Error:');
        expect(readFileSync(join(root, 'watch.log'), 'utf8')).toContain('Build failed. Error:');
        expect(lstatSync(join(root, 'watch.log')).mode & 0o777).toBe(0o600);
      } finally { await watch.stop(); }
    } finally { rmSync(root, { recursive: true, force: true }); }
  });
  test('identity is unique and image ownership is exact', () => {
    const a = newIdentity(), b = newIdentity();
    expect(a.project).not.toBe(b.project);
    for (const service of ['app', 'db', 'cache']) {
      expect(`0123456789ab_${a.project}-${service}-1`.length).toBeLessThanOrEqual(63);
    }
    expect(imageOwned(a, a.image, { 'com.dockair.tests.compose-rebuild.owner': a.owner })).toBe(true);
    expect(imageOwned(a, b.image, {})).toBe(false);
    expect(imageOwned(a, a.image, null)).toBe(false);
  });
  test('ambient configuration is removed', () => {
    expect(sanitizedEnvironment({ PATH: '/bin', DOCKER_HOST: 'bad', COMPOSE_FILE: 'bad', BUILDX_BUILDER: 'bad', BUILDKIT_HOST: 'bad', DOCKAIR_TEST: 'bad', DEBUG: '1' })).toEqual({ PATH: '/bin' });
    const e = privateEnvironment({ PATH: '/bin', DOCKER_CONTEXT: 'bad', COMPOSE_FILE: 'bad' }, '/private/root', newIdentity());
    expect(e.DOCKER_CONTEXT).toBeUndefined(); expect(e.COMPOSE_FILE).toBeUndefined();
    expect(e.BUILDX_BUILDER).toBe('default'); expect(e.DOCKER_HOST).toBe('unix:///private/root/docker.sock');
  });
  test('marker guard fails closed before effects', () => {
    const root = mkdtempSync(join(tmpdir(), 'rebuild-test-'));
    try {
      mkdirSync(join(root, 'docker-config'), { mode: 0o700 });
      mkdirSync(join(root, 'tmp'), { mode: 0o700 });
      writeFileSync(join(root, 'fixture.json'), JSON.stringify({ kind: 'wrong', dataDir: join(root, 'state') }), { mode: 0o600 });
      const env = { DOCKAIR_VERIFY_ROOT: root, DOCKER_HOST: `unix://${root}/docker.sock`, DOCKER_CONFIG: join(root, 'docker-config'), TMPDIR: join(root, 'tmp') };
      expect(() => validateRoot(env, ['unexpected'])).toThrow();
      expect(() => validateRoot(env, [])).toThrow(); // absent socket must never be accepted
      expect(() => validateRoot({ ...env, DOCKAIR_VERIFY_ROOT: 'relative' }, [])).toThrow();
    } finally { rmSync(root, { recursive: true, force: true }); }
  });
  test('valid socket cannot bypass a malformed marker', async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), 'rebuild-marker-')));
    const server = createServer();
    try {
      mkdirSync(join(root, 'docker-config'), { mode: 0o700 });
      mkdirSync(join(root, 'tmp'), { mode: 0o700 });
      const marker = join(root, 'fixture.json');
      writeFileSync(marker, JSON.stringify({ kind: 'wrong', dataDir: join(root, 'state') }), { mode: 0o600 });
      await new Promise<void>((resolve, reject) => server.once('error', reject).listen(join(root, 'docker.sock'), resolve));
      const env = { DOCKAIR_VERIFY_ROOT: root, DOCKER_HOST: `unix://${root}/docker.sock`, DOCKER_CONFIG: join(root, 'docker-config'), TMPDIR: join(root, 'tmp') };
      expect(() => validateRoot(env, [])).toThrow();
      writeFileSync(marker, JSON.stringify({ kind: 'compose-rebuild', dataDir: join(root, 'state') }));
      expect(validateRoot(env, [])).toBe(root);
      expect(() => validateRoot({ ...env, DOCKER_HOST: 'unix:///other' }, [])).toThrow();
    } finally { await new Promise<void>(resolve => server.close(() => resolve())); rmSync(root, { recursive: true, force: true }); }
  });
  test('accepts Swift-style tmp alias but rejects a direct symlink root', async () => {
    const hasAlias = existsSync('/private/tmp') && realpathSync('/tmp') === realpathSync('/private/tmp') && realpathSync('/tmp') !== '/tmp';
    const root = mkdtempSync(join(hasAlias ? '/tmp' : tmpdir(), 'rebuild-alias-'));
    const link = `${root}-link`;
    const server = createServer();
    try {
      mkdirSync(join(root, 'docker-config'), { mode: 0o700 });
      mkdirSync(join(root, 'tmp'), { mode: 0o700 });
      writeFileSync(join(root, 'fixture.json'), JSON.stringify({ kind: 'compose-rebuild', dataDir: join(root, 'state') }), { mode: 0o600 });
      await new Promise<void>((resolve, reject) => server.once('error', reject).listen(join(root, 'docker.sock'), resolve));
      const env = { DOCKAIR_VERIFY_ROOT: root, DOCKER_HOST: `unix://${root}/docker.sock`, DOCKER_CONFIG: join(root, 'docker-config'), TMPDIR: join(root, 'tmp') };
      if (hasAlias) expect(realpathSync(root)).not.toBe(root);
      expect(validateRoot(env, [])).toBe(root);
      symlinkSync(root, link);
      expect(() => validateRoot({ ...env, DOCKAIR_VERIFY_ROOT: link }, [])).toThrow();
      expect(() => validateRoot({ ...env, TMPDIR: '/tmp' }, [])).toThrow();
    } finally {
      await new Promise<void>(resolve => server.close(() => resolve()));
      rmSync(link, { force: true });
      rmSync(root, { recursive: true, force: true });
    }
  });
  test('fixture labels and immutable input', () => {
    const compose = readFileSync(new URL('../../examples/compose-rebuild/compose.yaml', import.meta.url), 'utf8');
    expect(compose).toContain('action: rebuild'); expect(compose.match(/pull_policy: never/g)?.length).toBe(3);
    expect(compose).toContain('labels: &owner'); expect(compose.match(/labels: \*owner/g)?.length).toBe(6);
    const parsed = Bun.YAML.parse(compose) as { services: Record<string, { cpus: number }>; [key: string]: unknown };
    expect(Object.keys(parsed.services)).toHaveLength(3);
    for (const service of Object.values(parsed.services)) expect(Number.isInteger(service.cpus) && service.cpus > 0).toBe(true);
    const checkLabels = (value: unknown): void => {
      if (!value || typeof value !== 'object') return;
      for (const [key, child] of Object.entries(value)) {
        if (key === 'labels' && child && typeof child === 'object') {
          for (const name of Object.keys(child)) expect(name.startsWith('io.dockair.')).toBe(false);
        }
        checkLabels(child);
      }
    };
    checkLabels(parsed);
    expect(readFileSync(new URL('../../examples/compose-rebuild/app/Dockerfile', import.meta.url), 'utf8')).toContain('COPY server.py message.txt ./');
  });
  test('interrupts and reaps an actual mock docker process', async () => {
    const root = mkdtempSync(join(tmpdir(), 'rebuild-child-'));
    try {
      mkdirSync(join(root, 'work'));
      const docker = join(root, 'docker');
      writeFileSync(docker, '#!/bin/sh\ntrap "exit 0" TERM\nwhile :; do sleep 0.1; done\n');
      chmodSync(docker, 0o755);
      const controller = new AbortController();
      const runner = childRunner(root, { PATH: `${root}:/bin:/usr/bin` }, controller.signal);
      const running = runner.run(['mock']);
      await new Promise(resolve => setTimeout(resolve, 100));
      controller.abort();
      await expect(running).rejects.toThrow('interrupted');
      await expect(runner.run(['mock'])).rejects.toThrow();
    } finally { rmSync(root, { recursive: true, force: true }); }
  });
  test('cleanup failure after watch termination is reported', async () => {
    const id = newIdentity();
    const calls: string[] = [];
    const runner: Runner = {
      async run(args, _timeout, cleanup) {
        if (cleanup) { calls.push('cleanup'); throw new Error('cleanup failed'); }
        if (args.includes('watch')) throw new Error('unexpected');
        if (args.includes('build')) throw new Error('build failed');
        return { stdout: '', stderr: '' };
      },
      watch() { throw new Error('unexpected watch'); },
      async http() { return ''; }, async sleep() {}, mutate() {},
    };
    await expect(verify(runner, id)).rejects.toThrow('cleanup failed');
    expect(calls).toEqual(['cleanup']);
  });
  test.each(['late', 'wrong-owner', 'persistent'] as const)('cleanup retry: %s', async scenario => {
    const id = newIdentity(); let downs = 0; let remaining = scenario === 'persistent';
    const runner: Runner = {
      async run(args, _timeout, cleanup) {
        if (!cleanup) throw new Error('original verification failure');
        if (args.includes('down')) {
          downs++;
          if (scenario === 'persistent') throw new Error('persistent down failure');
          if (downs === 1) { remaining = true; throw new Error('network in use'); }
          remaining = false;
          return { stdout: '', stderr: '' };
        }
        if (args[1] === 'ls') return { stdout: args[0] === 'container' && remaining ? 'db' : '', stderr: '' };
        if (args[1] === 'inspect') return { stdout: JSON.stringify([{ Config: { Labels: {
          'com.docker.compose.project': id.project,
          'com.dockair.tests.compose-rebuild.owner': scenario === 'wrong-owner' && downs ? 'other' : id.owner,
        } } }]), stderr: '' };
        throw new Error('unexpected cleanup command');
      },
      watch() { throw new Error('unexpected watch'); }, async http() { return ''; }, async sleep() {}, mutate() {},
    };
    let error = '';
    try { await verify(runner, id); } catch (e) { error = String(e); }
    expect(error).toContain('original verification failure');
    expect(downs).toBe(scenario === 'wrong-owner' ? 1 : scenario === 'late' ? 2 : 3);
    if (scenario === 'late') { expect(remaining).toBe(false); expect(error).not.toContain('compose cleanup'); }
    if (scenario === 'wrong-owner') expect(error).toContain('unowned container');
    if (scenario === 'persistent') expect(error).toContain('persistent down failure');
  });
  test('never tears down if watch cannot be reaped', async () => {
    const id = newIdentity();
    const calls: string[] = [];
    const runner: Runner = {
      async run(args) {
        calls.push(args.join(' '));
        if (args.includes('ps')) return { stdout: args.at(-1)!, stderr: '' };
        if (args[0] === 'container') return { stdout: JSON.stringify([{ Id: args.at(-1), State: { StartedAt: 'start' } }]), stderr: '' };
        if (args.includes('port')) return { stdout: '127.0.0.1:12345', stderr: '' };
        return { stdout: '', stderr: '' };
      },
      watch() { return { async ready() { throw new Error('not ready'); }, assertAlive() {}, async stop() { throw new Error('reap failed'); } }; },
      async http() { return 'before-rebuild\n'; }, async sleep() {}, mutate() {},
    };
    await expect(verify(runner, id)).rejects.toThrow('reap failed');
    expect(calls.some(call => call.includes('down --volumes'))).toBe(false);
  });
  test('runs rebuild sequence and stops watch before ownership checked cleanup', async () => {
    const id = newIdentity(), calls: string[] = []; let appCount = 0, mutated = false;
    const runner: Runner = {
      async run(args) {
        const cmd = args.join(' '); calls.push(cmd); let stdout = '';
        if (cmd.includes(' ps -q ')) stdout = args.at(-1)!;
        else if (cmd.startsWith('container inspect ')) {
          const name = args.at(-1)!; const ident = name === 'app' ? (++appCount === 1 ? 'old' : 'new') : name;
          stdout = JSON.stringify([{ Id: ident, State: { StartedAt: 'unchanged' }, Config: { Labels: { 'com.dockair.tests.compose-rebuild.owner': id.owner } } }]);
        } else if (cmd.includes(' port app ')) stdout = '127.0.0.1:12345';
        else if (cmd.includes('SELECT value') || cmd.includes(' GET rebuild-probe')) stdout = 'persisted';
        return { stdout, stderr: '' };
      },
      watch(args) { calls.push(args.join(' ')); return { async ready() {}, assertAlive() {}, async stop() { calls.push('watch stopped'); } }; },
      async http() { return mutated ? 'DockAir rebuilt fixture' : 'before-rebuild\n'; }, async sleep() {}, mutate() { mutated = true; },
    };
    await verify(runner, id);
    expect(calls.some(x => x.includes('build --builder default --pull=false'))).toBe(true);
    expect(calls.some(x => x.includes('up --no-build --pull never --wait'))).toBe(true);
    expect(calls.findIndex(x => x === 'watch stopped')).toBeLessThan(calls.findIndex(x => x.includes('down --volumes')));
    expect(calls.some(x => /\brmi\b|--rmi/.test(x))).toBe(false);
  });
});
