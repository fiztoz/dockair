#!/usr/bin/env bun
import { spawn } from 'node:child_process';
import { assertDockairStatus, BoundedLog, delay, spawnWatch, terminateWatch, validateVerifyRoot } from '../compose-watch/verify-lib.mjs';
import { closeSync, cpSync, ftruncateSync, lstatSync, openSync, writeFileSync, writeSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { newIdentity, sanitizedEnvironment } from './guardrails';

const label = 'com.dockair.tests.compose-rebuild.owner';
type Identity = ReturnType<typeof newIdentity>;
type Result = { stdout: string; stderr: string };
type Watch = { ready(): Promise<void>; assertAlive(): void; stop(): Promise<void>; diagnostic?(): string };

/** Only the two known Compose failures are actionable; never echo arbitrary output. */
export function watchFailure(text: string): string | undefined {
  return ['Build failed. Error:', 'Failed to recreate and restart service(s) after update. Error:'].find(message => text.includes(message));
}

function watchDiagnostic(text: string): string {
  const markers = ['Watch enabled', 'Build failed. Error:', 'Failed to recreate and restart service(s) after update. Error:'];
  return markers.filter(marker => text.includes(marker)).join('; ') || 'no recognized watch events';
}
export type Runner = {
  run(args: string[], timeout?: number, cleanup?: boolean): Promise<Result>;
  watch(args: string[]): Watch;
  http(port: number): Promise<string>;
  sleep(ms: number): Promise<void>;
  mutate(): void;
};

/** Validate the wrapper's private fixture before creating files or running commands. */
export function validateRoot(env: NodeJS.ProcessEnv, args: string[]): string {
  if (args.length) throw new Error('arguments are not accepted');
  const { root } = validateVerifyRoot(env, 'compose-rebuild');
  const marker = lstatSync(join(root, 'fixture.json'));
  if ((marker.mode & 0o077) !== 0 || marker.size > 16 * 1024) throw new Error('unsafe fixture marker');
  return root;
}

export function privateEnvironment(source: NodeJS.ProcessEnv, root: string, id: Identity): NodeJS.ProcessEnv {
  return { ...sanitizedEnvironment(source), DOCKER_HOST: `unix://${root}/docker.sock`, DOCKER_CONFIG: join(root, 'docker-config'), BUILDX_BUILDER: 'default', DOCKER_BUILDKIT: '1', REBUILD_OWNER: id.owner, REBUILD_IMAGE: id.image };
}

export function childRunner(root: string, env: NodeJS.ProcessEnv, signal: AbortSignal): Runner {
  const cwd = join(root, 'work');
  let unreaped = false;
  let cleanupDeadline = 0;
  return {
    async run(args, timeout = 120_000, cleanup = false) {
      const activeSignal = cleanup ? undefined : signal;
      if (unreaped) throw new Error('refusing cleanup: previous docker child may still be running');
      if (cleanup) {
        cleanupDeadline ||= Date.now() + 90_000;
        if (Date.now() >= cleanupDeadline) throw new Error('cleanup deadline exceeded');
        timeout = Math.min(timeout, cleanupDeadline - Date.now());
      }
      activeSignal?.throwIfAborted();
      const child = spawn('docker', args, { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
      const stdout = new BoundedLog(64 * 1024), stderr = new BoundedLog(64 * 1024);
      child.stdout.on('data', chunk => stdout.push(chunk));
      child.stderr.on('data', chunk => stderr.push(chunk));
      let interrupted = false;
      let killTimer: ReturnType<typeof setTimeout> | undefined;
      let reapTimer: ReturnType<typeof setTimeout> | undefined;
      return await new Promise<Result>((resolve, reject) => {
        let settled = false;
        const finish = (error?: Error) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer); clearTimeout(killTimer); clearTimeout(reapTimer);
          activeSignal?.removeEventListener('abort', interrupt);
          if (error) reject(error); else resolve({ stdout: stdout.text(), stderr: stderr.text() });
        };
        const interrupt = () => {
          if (interrupted) return;
          interrupted = true;
          child.kill('SIGTERM');
          killTimer = setTimeout(() => child.kill('SIGKILL'), 2000);
          reapTimer = setTimeout(() => {
            unreaped = true;
            finish(new Error('docker child could not be reaped'));
          }, 5000);
        };
        const timer = setTimeout(interrupt, timeout);
        activeSignal?.addEventListener('abort', interrupt, { once: true });
        if (activeSignal?.aborted) interrupt();
        child.on('error', () => finish(new Error('docker child failed')));
        child.on('close', code => finish(interrupted ? new Error('docker command interrupted') : code === 0 ? undefined : new Error(`docker command failed (${code}): ${stderr.text()}`)));
      });
    },
    watch(args) {
      // Exclusive creation prevents following an existing symlink or weakening its mode.
      const fd = openSync(join(root, 'watch.log'), 'wx', 0o600);
      let child: ReturnType<typeof spawnWatch>['child'], log: ReturnType<typeof spawnWatch>['log'], spawned: ReturnType<typeof spawnWatch>['spawned'];
      try { ({ child, log, spawned } = spawnWatch(args, { cwd, env })); } catch (e) { closeSync(fd); throw e; }
      const persist = () => {
        const bytes = Buffer.from(log.text());
        const tail = bytes.subarray(Math.max(0, bytes.length - 64 * 1024));
        ftruncateSync(fd, 0);
        writeSync(fd, tail, 0, tail.length, 0);
      };
      child.stdout.on('data', persist);
      child.stderr.on('data', persist);
      let exited = false;
      child.once('close', () => { exited = true; try { persist(); } finally { closeSync(fd); } });
      return {
        async ready() {
          if (!await spawned) throw new Error('watch failed to spawn');
          const deadline = Date.now() + 30_000;
          while (Date.now() < deadline) {
            signal.throwIfAborted();
            if (exited || child.exitCode !== null || child.signalCode !== null) throw new Error(`watch exited before readiness: ${watchDiagnostic(log.text())}`);
            const failure = watchFailure(log.text());
            if (failure) throw new Error(`watch failed: ${failure}`);
            if (log.text().includes('Watch enabled')) return;
            await delay(100, signal);
          }
          throw new Error(`watch readiness timed out: ${watchDiagnostic(log.text())}`);
        },
        assertAlive() {
          const failure = watchFailure(log.text());
          if (failure) throw new Error(`watch failed: ${failure}`);
          if (exited || child.exitCode !== null || child.signalCode !== null) throw new Error(`watch exited unexpectedly: ${watchDiagnostic(log.text())}`);
        },
        diagnostic() { return watchDiagnostic(log.text()); },
        async stop() { await terminateWatch(child, { graceMs: 2000, killGraceMs: 3000 }); },
      };
    },
    async http(port) { const response = await fetch(`http://127.0.0.1:${port}/`, { signal: AbortSignal.any([signal, AbortSignal.timeout(3000)]) }); if (!response.ok) throw new Error(`HTTP ${response.status}`); return response.text(); },
    sleep: ms => delay(ms, signal),
    mutate: () => writeFileSync(join(cwd, 'app/message.txt'), 'DockAir rebuilt fixture\n'),
  };
}

/** Exercise the fixture with an injectable process boundary for offline tests. */
export async function verify(r: Runner, id: Identity): Promise<void> {
  const base = ['compose', '-p', id.project, '-f', 'compose.yaml'];
  const run = async (...args: string[]) => (await r.run([...base, ...args])).stdout.trim();
  const inspect = async (kind: string, name: string, cleanup = false) => JSON.parse((await r.run([kind, 'inspect', name], 15_000, cleanup)).stdout)[0];
  const container = async (service: string) => { const name = await run('ps', '-q', service); if (!name) throw new Error(`missing ${service}`); const obj = await inspect('container', name); if (typeof obj?.Id !== 'string' || !obj.Id.trim() || typeof obj?.State?.StartedAt !== 'string' || !obj.State.StartedAt.trim()) throw new Error(`invalid ${service} identity`); return { id: obj.Id, started: obj.State.StartedAt }; };
  const port = async () => { const value = await run('port', 'app', '8000'); const match = /^127\.0\.0\.1:(\d+)$/.exec(value); if (!match) throw new Error(`unexpected published port: ${value}`); return Number(match[1]); };
  let watch: Watch | undefined; let attempted = false; let failure: unknown;
  try {
    attempted = true;
    await run('build', '--builder', 'default', '--pull=false');
    await run('up', '--no-build', '--pull', 'never', '--wait');
    await run('exec', '-T', 'db', 'psql', '-U', 'postgres', '-c', "CREATE TABLE rebuild_probe (value text); INSERT INTO rebuild_probe VALUES ('persisted');");
    await run('exec', '-T', 'cache', 'redis-cli', 'SET', 'rebuild-probe', 'persisted');
    const app = await container('app'), db = await container('db'), cache = await container('cache');
    const oldBody = await r.http(await port());
    if (oldBody !== 'before-rebuild\n') throw new Error('unexpected initial response');
    watch = r.watch([...base, 'watch', '--no-up']);
    await watch.ready();
    r.mutate();
    let rebuilt = false;
    let lastId = 'not observed', lastBody = 'not observed', lastError = 'none';
    for (let i = 0; i < 90; i++) {
      await r.sleep(2000);
      watch.assertAlive();
      let phase = 'inspect';
      try {
        const current = await container('app');
        lastId = /^[a-zA-Z0-9_-]{1,128}$/.test(current.id) ? current.id : 'invalid identity';
        phase = 'HTTP/port';
        const body = await r.http(await port());
        lastBody = body === oldBody ? 'initial response' : body.includes('DockAir rebuilt fixture') ? 'rebuilt fixture response' : 'other response (withheld)';
        lastError = 'none';
        if (current.id !== app.id && body.includes('DockAir rebuilt fixture') && body !== oldBody) { rebuilt = true; break; }
      } catch (e) { lastError = `${phase}: ${e instanceof Error && /^[A-Za-z]{1,32}$/.test(e.name) ? e.name : 'Error'} (details withheld)`; }
    }
    if (!rebuilt) throw new Error(`watch did not rebuild and serve the new content; old app ID: ${/^[a-zA-Z0-9_-]{1,128}$/.test(app.id) ? app.id : 'invalid identity'}; last app ID: ${lastId}; last body: ${lastBody}; last inspect/HTTP error: ${lastError}; watch tail: ${watch.diagnostic?.() ?? 'unavailable'}`);
    watch.assertAlive();
    for (const [service, before] of [['db', db], ['cache', cache]] as const) {
      const after = await container(service);
      if (before.id !== after.id || before.started !== after.started) throw new Error(`${service} restarted or was replaced`);
    }
    if (await run('exec', '-T', 'db', 'psql', '-U', 'postgres', '-tAc', 'SELECT value FROM rebuild_probe') !== 'persisted') throw new Error('database seed lost');
    if (await run('exec', '-T', 'cache', 'redis-cli', 'GET', 'rebuild-probe') !== 'persisted') throw new Error('cache seed lost');
  } catch (e) { failure = e; }
  const cleanup: string[] = [];
  if (watch) try { await watch.stop(); } catch (e) { cleanup.push(`watch: ${e}`); }
  if (attempted && cleanup.length === 0) try {
    // Verify the full inventory before every destructive pass and after every down.
    const inventory = async () => {
      let count = 0;
      for (const [kind, list] of [
        ['container', ['container', 'ls', '-aq', '--filter', `label=com.docker.compose.project=${id.project}`]],
        ['network', ['network', 'ls', '-q', '--filter', `label=com.docker.compose.project=${id.project}`]],
        ['volume', ['volume', 'ls', '-q', '--filter', `label=com.docker.compose.project=${id.project}`]],
      ] as const) {
        const names = (await r.run([...list], 15_000, true)).stdout.trim().split(/\s+/).filter(Boolean);
        for (const name of names) {
          const obj = await inspect(kind, name, true);
          const labels = kind === 'container' ? obj?.Config?.Labels : obj?.Labels;
          if (labels?.[label] !== id.owner || labels?.['com.docker.compose.project'] !== id.project) throw new Error(`unowned ${kind} ${name}`);
          count++;
        }
      }
      return count;
    };
    await inventory();
    for (let pass = 0; pass < 3; pass++) {
      let downFailure: unknown;
      try { await r.run([...base, 'down', '--volumes'], 30_000, true); } catch (e) { downFailure = e; }
      const remaining = await inventory(); // Failure here must never lead to a retry.
      if (!downFailure && remaining === 0) break;
      if (pass === 2) throw new Error(`cleanup incomplete: ${downFailure ?? `${remaining} project resources remain`}`);
      // Independent of the pipeline abort signal; commands enforce the cleanup deadline.
      await delay(1000);
      await inventory(); // Recheck after the delay, immediately before the next pass.
    }
  } catch (e) { cleanup.push(`compose cleanup: ${e}`); }
  if (failure || cleanup.length) throw new Error([failure ? `verification: ${failure}` : '', ...cleanup].filter(Boolean).join('\n'));
}

export function prepareRebuildCheckout(root: string) {
  const id = newIdentity();
  writeFileSync(join(root, 'rebuild-owner.json'), JSON.stringify({ kind: 'compose-rebuild', ...id }) + '\n', { mode: 0o600, flag: 'wx' });
  cpSync(fileURLToPath(new URL('.', import.meta.url)), join(root, 'work'), { recursive: true, errorOnExist: true, force: false });
  return id;
}

async function main() {
  const root = validateRoot(process.env, process.argv.slice(2));
  const id = prepareRebuildCheckout(root);
  const controller = new AbortController();
  const abort = () => controller.abort('interrupted');
  process.on('SIGINT', abort);
  process.on('SIGTERM', abort);
  const timer = setTimeout(() => controller.abort('deadline'), 300_000);
  try {
    await assertDockairStatus({ socket: join(root, 'docker.sock'), dataDir: join(root, 'state') }, { signal: controller.signal });
    await verify(childRunner(root, privateEnvironment(process.env, root, id), controller.signal), id);
    controller.signal.throwIfAborted();
    console.log('compose-rebuild-ok');
  } finally {
    clearTimeout(timer);
    process.removeListener('SIGINT', abort);
    process.removeListener('SIGTERM', abort);
  }
}
if (import.meta.main) main().catch(e => { console.error(e); process.exitCode = 1; });
