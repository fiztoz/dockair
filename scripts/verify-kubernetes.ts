import { spawn } from 'node:child_process';
import { lstatSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';

// Cluster lifecycle goes through Apple's experimental CLI. Only the opt-in OCI build uses DockAir.
const image = 'docker.io/library/busybox:1.37.0';
const cli = process.env.DOCKAIR_TEST_RUNTIME || 'container';
const kubectl = process.env.DOCKAIR_TEST_KUBECTL || 'kubectl';
export type Run = (bin: string, args: string[], config: string, timeout: number, input?: Buffer | string) => Promise<string>;

// Each command leads its own process group, so a terminal's Ctrl-C reaches only this script. It lets a
// native create finish and then removes the cluster. (Bun's execFile ignores `detached`.)
export const execute: Run = (bin, args, config, timeout, input) => new Promise((resolve, reject) => {
  const { PATH, HOME, USER, TMPDIR } = process.env;
  const env = { PATH, HOME, USER, TMPDIR, KUBECONFIG: config };
  const child = spawn(bin, args, { env, detached: true });
  const output = { stdout: '', stderr: '' };
  const stage = args.filter(arg => !arg.startsWith('-')).slice(0, 2).join(' ');
  let killed = '';
  const kill = (reason: string) => {
    killed ||= reason;
    try { process.kill(-child.pid!, 'SIGKILL'); } catch { /* already gone */ }
  };
  const timer = setTimeout(kill, timeout, 'timed out');
  for (const name of ['stdout', 'stderr'] as const) {
    child[name].setEncoding('utf8').on('data', chunk => {
      output[name] += chunk;
      if (output[name].length > (4 << 20)) kill('too much output');
    });
  }
  child.on('error', () => { clearTimeout(timer); reject(new Error(`${stage} failed (cannot run ${bin})`)); });
  child.on('close', (code, sig) => {
    clearTimeout(timer);
    const stdout = output.stdout.trim();
    if (!killed && code === 0) {
      if (bin === cli && args[0] === 'inspect' && !stdout) return reject(new Error('Empty inspect result'));
      return resolve(stdout);
    }
    // `container list --all` hides cluster nodes, including orphaned ones. Only an
    // explicit not-found from inspect proves absence; an XPC failure does not.
    if (!killed && bin === cli && args[0] === 'inspect' && code === 1 &&
        output.stderr.trim() === `Error: container not found: ${args[1]}`) return resolve('');
    // CLI errors can contain kubeconfig contents or registry details. Report the
    // failing stage, not arbitrary output.
    const reason = ['ImagePullBackOff', 'ErrImagePull', 'timed out', 'unauthorized',
      'connection refused', 'no such host', 'already exists', 'not running', 'iptables']
      .find(text => output.stderr.toLowerCase().includes(text.toLowerCase()));
    reject(new Error(`${stage} failed (${killed || (reason ?? sig ?? code)})`));
  });
  // A command that exits early can close stdin; wait for its exit before teardown.
  child.stdin.on('error', () => {}).end(input);
});

function decode(text: string) {
  try { return JSON.parse(text); } catch { throw new Error('Invalid CLI JSON'); }
}

interface Cluster {
  name: string;
  creationDate: number | string;
  nodes: { name: string }[];
  sharedImageStore: boolean;
}

export async function verify(run: Run, signal: AbortSignal, report: (message: string) => void, build = false) {
  const name = `dockair-k8s-${crypto.randomUUID()}`;
  // Apple resolves a colon-separated KUBECONFIG to one of several files. Never
  // allow that interpretation, or pre-create an empty file (broken on 1.7.1).
  if (tmpdir().includes(':')) throw new Error('TMPDIR must not contain a colon');
  const dir = mkdtempSync(join(tmpdir(), 'dockair-k8s-'));
  const config = join(dir, 'config');
  let cleaning = false;
  const command = (bin: string, args: string[], timeout = 30_000, input?: Buffer | string) => {
    if (!cleaning) signal.throwIfAborted();
    return run(bin, args, config, timeout, input);
  };
  const apple = (...args: string[]) => command(cli, args);
  const kube = (...args: string[]) => command(kubectl, [
    `--kubeconfig=${config}`, `--context=${name}`, `--cache-dir=${dir}/cache`, '--request-timeout=120s', ...args,
  ], 135_000);
  const clusters = async (): Promise<Cluster[]> => {
    // Also take the ownership snapshot if interrupted during cluster create.
    const rows = decode(await run(cli, ['cluster', 'list', '--format', 'json'], config, 30_000));
    if (!Array.isArray(rows) || rows.some(r => !r?.configuration?.name || r.configuration.creationDate == null)) {
      throw new Error('Invalid cluster inventory');
    }
    return rows.map(r => r.configuration);
  };
  const isSingleNode = (c: Cluster) => c.nodes?.length === 1 && c.nodes[0].name === name && c.sharedImageStore === false;
  const ids = (items: Cluster[]) => items.map(c => JSON.stringify([c.name, c.creationDate])).sort().join('\n');
  const containers = async () => (await apple('list', '--all', '--quiet')).split('\n').sort().join('\n');
  try {
    const health = decode(await apple('system', 'status', '--format', 'json'));
    const version = health.server?.version;
    if (health.status !== 'running' || health.client?.version !== version || !['1.7.1', '1.8.0'].includes(version)) {
      throw new Error('Requires a running, matching Apple Container CLI/server pair (1.7.1 or 1.8.0)');
    }
    const client = decode(await command(kubectl, ['version', '--client', '-o', 'json'])).clientVersion?.gitVersion;
    if (!/^v\d+\.\d+\.\d+[\w.+-]*$/.test(client)) throw new Error('Cannot identify kubectl');
    const tag = `docker.io/library/${name}:proof`;
    const archive = join(dir, 'proof.tar');
    if (build) {
      if (version !== '1.8.0') throw new Error('DockAir build verification requires Apple Container 1.8.0');
      const host = await command('docker', ['context', 'inspect', 'dockair', '--format', '{{.Endpoints.docker.Host}}']);
      if (host !== `unix://${homedir()}/.dockair/docker.sock`) throw new Error('Expected the local DockAir socket');
      report('Building one ARM64 OCI archive through DockAir');
      // A Dockerfile on stdin gives BuildKit an empty context, never the repo or private directory.
      await command('docker', ['--context', 'dockair', 'buildx', 'build', '--builder', 'dockair', '--platform=linux/arm64',
        '--provenance=false', '-t', tag, '--output', `type=oci,dest=${archive}`, '-'], 240_000,
        `FROM alpine:3.22\nRUN echo ${name} > /proof\nCMD ["cat", "/proof"]\n`);
      const file = lstatSync(archive);
      if (!file.isFile() || !file.size || file.size > (32 << 20)) throw new Error('Unexpected proof archive');
    }
    const before = await clusters();
    const ordinary = await containers();
    if (before.some(c => c.name === name) || await apple('inspect', name)) throw new Error('Cluster name already in use');
    report(`Apple Container ${version}, kubectl ${client}; creating ${name}`);
    const start = performance.now();
    let owned: Cluster | undefined;
    try {
      await command(cli, ['cluster', 'create', '--name', name, '--cpus', '2', '--memory', '3g'], 600_000);
      owned = (await clusters()).find(c => c.name === name);
      if (!owned || !isSingleNode(owned)) {
        throw new Error('Expected one private node with image sharing off');
      }
      // ClusterCreate can succeed after only warning about a kubeconfig write failure.
      const file = lstatSync(config);
      if (!file.isFile() || !file.size || (file.mode & 0o077)) throw new Error('Missing or unsafe private kubeconfig');
      await kube('wait', '--for=condition=Ready', 'node', '--all', '--timeout=90s');
      const nodes = decode(await kube('get', 'nodes', '-o', 'json')).items;
      if (nodes.length !== 1 || nodes[0].metadata.name !== name) throw new Error('Unexpected Kubernetes node identity');
      report(`Single node Ready in ${Math.round(performance.now() - start)} ms; testing HTTP and service DNS`);
      await kube('run', 'web', `--image=${image}`, '--restart=Never', '--command', '--', 'sh', '-c',
        `echo ${name} >/tmp/proof.txt && exec httpd -f -p 8080 -h /tmp`);
      await kube('expose', 'pod', 'web', '--port=8080');
      await kube('wait', '--for=condition=Ready', 'pod/web', '--timeout=90s');
      await kube('run', 'client', `--image=${image}`, '--restart=Never', '--command', '--', 'sh', '-c',
        'for i in $(seq 1 30); do wget -qO- -T 2 http://web:8080/proof.txt && exit 0; sleep 1; done; exit 1');
      await kube('wait', '--for=jsonpath={.status.phase}=Succeeded', 'pod/client', '--timeout=100s');
      if (await kube('logs', 'client') !== name) throw new Error('Unexpected ClusterIP response');
      if (await kube('get', '--raw=/api/v1/namespaces/default/pods/web:8080/proxy/proof.txt') !== name) {
        throw new Error('Unexpected API proxy response');
      }
      if (build) {
        const target = (await clusters()).find(c => c.name === name);
        if (!target || !isSingleNode(target) || target.creationDate !== owned.creationDate) {
          throw new Error('Cluster changed before image import');
        }
        // Import just this archive into the disposable node's containerd, not Apple's shared store.
        // The default transfer service cannot initialize the native unpacker on kindest/node v1.35.5.
        await command(cli, ['exec', '-i', name, 'ctr', '--namespace', 'k8s.io', 'images', 'import', '--local', '--snapshotter', 'native', '-'],
          90_000, readFileSync(archive));
        await kube('run', 'proof', `--image=${tag}`, '--image-pull-policy=Never', '--restart=Never');
        await kube('wait', '--for=jsonpath={.status.phase}=Succeeded', 'pod/proof', '--timeout=60s');
        if (await kube('logs', 'proof') !== name) throw new Error('Incorrect locally built image');
        report('DockAir OCI build executed with imagePullPolicy=Never');
      }
      const stats = decode(await apple('stats', name, '--no-stream', '--format', 'json'));
      const bytes = stats.find((row: { id: string }) => row.id === name)?.memoryUsageBytes;
      report(`Service DNS, ClusterIP and API proxy OK; node memory: ${Number.isFinite(bytes) ? `${bytes} bytes` : 'unavailable'}`);
    } finally {
      cleaning = true;
      const current = (await clusters()).find(c => c.name === name);
      if (current) {
        if (!owned || current.creationDate !== owned.creationDate || !isSingleNode(current)) {
          throw new Error(`Refusing to delete unconfirmed cluster ${name}; inspect manually`);
        }
        await command(cli, ['cluster', 'delete', '--name', name], 120_000);
      }
      if (await apple('inspect', name) || ids(await clusters()) !== ids(before) || await containers() !== ordinary) {
        throw new Error(`Inventory differs after teardown of ${name}; inspect manually`);
      }
      report('Node absent; cluster and ordinary container inventories restored');
    }
    signal.throwIfAborted();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

if (import.meta.main) {
  if (process.env.DOCKAIR_TEST_K8S !== '1') throw new Error('Set DOCKAIR_TEST_K8S=1 to create a temporary native cluster');
  process.umask(0o077);
  const stop = new AbortController();
  // Let an in-flight native create finish so we can identify and remove its result. The handlers stay
  // installed: a second Ctrl-C or a closed terminal must not end teardown.
  for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP'] as const) {
    process.on(sig, () => {
      if (!stop.signal.aborted) console.error(`${sig}: finishing the current step, then removing the cluster`);
      stop.abort(new Error(sig));
    });
  }
  try {
    await verify(execute, stop.signal, console.log, process.env.DOCKAIR_TEST_K8S_BUILD === '1');
  } catch (error) {
    console.error(error instanceof Error ? error.message : 'Kubernetes verification failed');
    process.exitCode = 1;
  }
}
