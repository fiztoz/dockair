import { expect, test } from 'bun:test';
import { spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { execute, verify, type Run } from '../verify-kubernetes';

function fixture(fault = '', version = '1.8.0') {
  const stop = new AbortController();
  const calls: string[][] = [];
  const deleted: string[] = [];
  const state = { name: '', config: '', live: false, workloads: 0 };
  const run: Run = async (bin, argv, config, timeout, input) => {
    expect(timeout).toBeGreaterThan(0);
    state.config ||= config;
    expect(config).toBe(state.config);
    expect(statSync(dirname(config)).mode & 0o077).toBe(0);
    calls.push(argv);
    const args = argv[0].startsWith('--kubeconfig=') ? argv.slice(4) : argv;
    const stage = args.slice(0, 2).join(' ');
    if (stage === 'system status') return JSON.stringify({ status: 'running', client: { version }, server: { version } });
    if (stage === 'version --client') return '{"clientVersion":{"gitVersion":"v1.35.5"}}';
    if (bin === 'docker') {
      if (stage === 'context inspect') return fault === 'remote' ? 'tcp://example.invalid' : `unix://${homedir()}/.dockair/docker.sock`;
      expect(args.at(-1)).toBe('-');
      expect(args).toContain(`type=oci,dest=${join(dirname(config), 'proof.tar')}`);
      expect(input).toContain('FROM alpine:3.22');
      expect(existsSync(config)).toBe(false);
      writeFileSync(join(dirname(config), 'proof.tar'), 'only the proof image');
      return '';
    }
    if (stage === 'exec -i') {
      expect(argv[2]).toBe(state.name);
      expect(argv.slice(3)).toEqual(['ctr', '--namespace', 'k8s.io', 'images', 'import', '--local', '--snapshotter', 'native', '-']);
      expect(input?.toString()).toBe('only the proof image');
      return '';
    }
    if (stage === 'list --all') return fault === 'container drift' && deleted.length ? 'unrelated\nnew' : 'unrelated';
    if (stage === 'cluster list') {
      const rows = [{ configuration: { name: 'existing', creationDate: fault === 'cluster drift' && deleted.length ? 9 : 1 } }];
      if (!state.live) return JSON.stringify(rows);
      const creationDate = fault === 'replacement' && state.workloads ? 3 : 2;
      return JSON.stringify([...rows, { configuration: { name: state.name, creationDate,
        sharedImageStore: fault === 'shared images',
        nodes: [{ name: state.name }, ...(fault === 'extra node' ? [{ name: `${state.name}-worker-1` }] : [])] } }]);
    }
    if (args[0] === 'inspect') {
      if (fault === 'collision') return '[{}]';
      if (fault === 'inspect' && deleted.length) throw new Error('XPC unavailable');
      return state.live || (fault === 'orphan' && deleted.length) ? '[{}]' : '';
    }
    if (stage === 'cluster create') {
      state.name = args[3];
      expect(state.name).toMatch(/^dockair-k8s-[a-f0-9-]+$/);
      expect(args).toEqual(['cluster', 'create', '--name', state.name, '--cpus', '2', '--memory', '3g']);
      expect(existsSync(config)).toBe(false);
      state.live = true;
      if (fault === 'unconfirmed') throw new Error('create interrupted with unknown outcome');
      if (fault === 'interrupt') stop.abort(new Error('interrupted'));
      if (fault !== 'missing') writeFileSync(config, 'fixture', { mode: 0o600 });
      if (fault === 'permission') chmodSync(config, 0o644);
      return '';
    }
    if (stage === 'cluster delete') {
      expect(args).toEqual(['cluster', 'delete', '--name', state.name]);
      deleted.push(state.name);
      state.live = false;
      return '';
    }
    if (args[0] === 'stats') return JSON.stringify([{ id: state.name, memoryUsageBytes: 4096 }]);
    expect(argv.slice(0, 4)).toEqual([`--kubeconfig=${config}`, `--context=${state.name}`,
      `--cache-dir=${dirname(config)}/cache`, '--request-timeout=120s']);
    state.workloads++;
    if (stage === 'get nodes') return JSON.stringify({ items: [{ metadata: { name: state.name } }] });
    if (stage === 'logs client') return fault === 'dns' ? 'wrong' : state.name;
    if (stage === 'logs proof') return fault === 'proof' ? 'wrong' : state.name;
    if (args[1]?.startsWith('--raw=')) return fault === 'proxy' ? 'wrong' : state.name;
    return '';
  };
  const messages: string[] = [];
  return { state, calls, deleted, messages, check: (build = false) => verify(run, stop.signal, message => messages.push(message), build) };
}

for (const version of ['1.7.1', '1.8.0']) {
  test(`native cluster protocol on ${version} uses private state and restores the baseline`, async () => {
    const f = fixture('', version);
    await f.check();
    expect(f.calls.some(args => args.includes('web') && args.includes('--command'))).toBe(true);
    expect(f.calls.some(args => args.includes('client') && args.at(-1)?.includes('http://web:8080/'))).toBe(true);
    expect(f.messages.join(' ')).toContain('4096 bytes');
    expect(f.calls.some(args => args.includes('buildx') || args.includes('import'))).toBe(false);
    expect(f.deleted).toEqual([f.state.name]);
    expect(existsSync(dirname(f.state.config))).toBe(false);
  });
}

test('build proof imports a single OCI image and forbids registry fallback', async () => {
  const f = fixture();
  await f.check(true);
  const tag = `docker.io/library/${f.state.name}:proof`;
  expect(f.calls.some(args => args.includes('buildx') && args.includes(tag))).toBe(true);
  expect(f.calls.some(args => args.includes('import'))).toBe(true);
  expect(f.calls.some(args => args.includes(`--image=${tag}`) && args.includes('--image-pull-policy=Never'))).toBe(true);
  expect(existsSync(dirname(f.state.config))).toBe(false);
});

test('wrong proof fails even when the pod succeeded', async () => {
  const f = fixture('proof');
  await expect(f.check(true)).rejects.toThrow('Incorrect locally built image');
  expect(f.deleted).toEqual([f.state.name]);
});

for (const [fault, version] of [['remote', '1.8.0'], ['unsupported', '1.7.1']]) {
  test(`refuses a ${fault} DockAir build before creating a cluster`, async () => {
    const f = fixture(fault, version);
    await expect(f.check(true)).rejects.toThrow();
    expect(f.calls.some(args => args.includes('buildx') || args.includes('create'))).toBe(false);
  });
}

for (const fault of ['missing', 'permission', 'interrupt', 'dns', 'proxy', 'orphan', 'inspect',
  'cluster drift', 'container drift']) {
  test(`fails closed and tears down the owned cluster: ${fault}`, async () => {
    const f = fixture(fault);
    await expect(f.check()).rejects.toThrow();
    expect(f.deleted).toEqual([f.state.name]);
    expect(existsSync(dirname(f.state.config))).toBe(false);
    if (['missing', 'permission', 'interrupt'].includes(fault)) expect(f.state.workloads).toBe(0);
  });
}

test('a replacement node never receives the archive', async () => {
  const f = fixture('replacement');
  await expect(f.check(true)).rejects.toThrow('Refusing to delete');
  expect(f.calls.some(args => args.includes('import'))).toBe(false);
  expect(f.deleted).toEqual([]);
});

for (const fault of ['collision', 'replacement', 'unconfirmed', 'unknown version', 'shared images', 'extra node']) {
  test(`never deletes an unowned cluster: ${fault}`, async () => {
    const f = fixture(fault, fault === 'unknown version' ? '1.9.0' : '1.8.0');
    await expect(f.check()).rejects.toThrow();
    expect(f.deleted).toEqual([]);
    if (fault === 'collision' || fault === 'unknown version') expect(f.calls.some(args => args.includes('create'))).toBe(false);
  });
}

/** A directory of fake commands that keep their state in files. */
function commands(scripts: Record<string, string>) {
  const dir = mkdtempSync(join(tmpdir(), 'dockair-k8s-test-'));
  for (const [name, body] of Object.entries(scripts)) writeFileSync(join(dir, name), `#!/bin/sh\n${body}\n`, { mode: 0o700 });
  return dir;
}

test('commands get a private environment and their output never reaches an error', async () => {
  const dir = commands({
    show: 'echo "$KUBECONFIG ${GITHUB_TOKEN-unset}"; ps -o pgid= -p $$; cat',
    leak: 'echo "client-key-data: secret" >&2; exit 3',
    hang: 'sleep 30',
  });
  process.env.GITHUB_TOKEN = 'hidden';
  try {
    const [environment, group, input] = (await execute(join(dir, 'show'), [], '/private/config', 5_000, 'sent')).split('\n');
    expect(environment).toBe('/private/config unset');
    expect(input).toBe('sent');
    const own = Bun.spawnSync(['ps', '-o', 'pgid=', '-p', String(process.pid)]).stdout.toString().trim();
    expect(group.trim()).not.toBe(own);
    await expect(execute(join(dir, 'leak'), ['get', '--raw=x', 'pod'], '', 5_000)).rejects.toThrow(/^get pod failed \(3\)$/);
    await expect(execute(join(dir, 'hang'), ['wait'], '', 200)).rejects.toThrow('wait failed (timed out)');
    await expect(execute(join(dir, 'none'), ['run'], '', 200)).rejects.toThrow('run failed (cannot run');
  } finally {
    delete process.env.GITHUB_TOKEN;
    rmSync(dir, { recursive: true });
  }
});

test.skipIf(!!process.env.DOCKAIR_TEST_RUNTIME)('only an explicit not-found counts as an absent node', async () => {
  const dir = commands({
    container: `case "$2" in
      gone) echo "Error: container not found: gone" >&2; exit 1;;
      other) echo "Error: container not found: gone" >&2; exit 1;;
      broken) echo "Error: XPC connection invalid" >&2; exit 1;;
      esac`,
  });
  const path = process.env.PATH;
  process.env.PATH = `${dir}:${path}`;
  try {
    expect(await execute('container', ['inspect', 'gone'], '', 5_000)).toBe('');
    for (const name of ['other', 'broken', 'empty']) {
      await expect(execute('container', ['inspect', name], '', 5_000)).rejects.toThrow();
    }
  } finally {
    process.env.PATH = path;
    rmSync(dir, { recursive: true });
  }
});

for (const signals of [['SIGINT', 'SIGINT'], ['SIGHUP', 'SIGTERM']] as const) {
  test(`${signals.join(' then ')} during create still removes the cluster and its credentials`, async () => {
    // The fake create ends early if the signal reaches it, as the real one would.
    const dir = commands({
      container: `cd "$(dirname "$0")"
        case "$1 $2" in
        "system status") echo '{"status":"running","client":{"version":"1.8.0"},"server":{"version":"1.8.0"}}';;
        "cluster list") if [ -f live ]; then n=$(cat live); echo '[{"configuration":{"name":"'$n'","creationDate":1,"sharedImageStore":false,"nodes":[{"name":"'$n'"}]}}]'; else echo '[]'; fi;;
        "cluster create") echo "$4" > creating; sleep 1; echo config > "$KUBECONFIG"; mv creating live;;
        "cluster delete") sleep 0.3; rm live; echo "$4" > deleted;;
        inspect*) [ -f live ] && echo '[{}]' && exit 0; echo "Error: container not found: $2" >&2; exit 1;;
        esac`,
      kubectl: `echo '{"clientVersion":{"gitVersion":"v1.35.5"}}'`,
    });
    const child = spawn(process.execPath, [join(import.meta.dir, '../verify-kubernetes.ts')], {
      detached: true, stdio: 'ignore',
      env: { ...process.env, DOCKAIR_TEST_K8S: '1', DOCKAIR_TEST_K8S_BUILD: '', TMPDIR: dir,
        DOCKAIR_TEST_RUNTIME: join(dir, 'container'), DOCKAIR_TEST_KUBECTL: join(dir, 'kubectl') },
    });
    const exited = new Promise(resolve => child.on('exit', resolve));
    try {
      for (let i = 0; !existsSync(join(dir, 'creating')); i++) {
        if (i > 400) throw new Error('create never started');
        await Bun.sleep(20);
      }
      // A terminal signals the whole foreground group.
      process.kill(-child.pid!, signals[0]);
      await Bun.sleep(200);
      process.kill(-child.pid!, signals[1]);
      expect(await exited).toBe(1);
      expect(readFileSync(join(dir, 'deleted'), 'utf8')).toStartWith('dockair-k8s-');
      expect(existsSync(join(dir, 'live'))).toBe(false);
      expect(readdirSync(dir).filter(name => name.startsWith('dockair-k8s-'))).toEqual([]);
    } finally {
      try { process.kill(-child.pid!, 'SIGKILL'); } catch { /* exited */ }
      rmSync(dir, { recursive: true });
    }
  }, 20_000);
}
