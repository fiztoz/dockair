// Disposable GitHub-hosted Macs only. This is NOT an uninstaller for user machines.
import { spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import {
  closeSync, constants, fstatSync, lstatSync, mkdirSync, mkdtempSync, openSync, readFileSync,
  readdirSync, readlinkSync, readSync, writeFileSync,
} from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const main = 'io.github.fiztoz.dockair';
const pod = `${main}.pod`;
const cli = 'usr/local/bin/dockair';
const licenses = 'usr/local/share/doc/dockair/licenses';
const app = 'Applications/DockAir.app';
const helpers = 'usr/local/libexec/dockair-pod';
const pkgutil = '/usr/sbin/pkgutil';
const installer = '/usr/sbin/installer';
const sudo = ['/usr/bin/sudo', '-n'];

function check(ok: unknown, message: string): asserts ok {
  if (!ok) throw new Error(message);
}

// Pin both the source release and its bytes. Never install a moving 'latest' as root.
export function baseline(version: string) {
  switch (version) {
    case '0.26.0': return { version: '0.25.0', digest: '4a399ec8fe68ef9b094ee2b4d300710af2e8326e0e330c9f55d5d9bcb53b60de' };
    case '0.27.0': return { version: '0.26.0', digest: 'b9e01f84b18935e0ba54247fb57c776ef7f50d63b76d1baf227bdcd6b39c45d2' };
    default: throw new Error('Pin the previous published installer for this release');
  }
}

export function requireHosted(env: NodeJS.ProcessEnv, platform: string, arch: string) {
  check(env.GITHUB_ACTIONS === 'true' && env.GITHUB_REPOSITORY === 'fiztoz/dockair' &&
    env.HOST_KIND === 'github-hosted' && platform === 'darwin' && arch === 'arm64',
  'Refusing system changes outside the disposable hosted Mac');
}

function digest(file: string) {
  const stat = lstatSync(file);
  check(stat.isFile() && stat.nlink === 1, `Not a standalone regular file: ${file}`);
  return createHash('sha256').update(readFileSync(file)).digest('hex');
}

type Package = { version: string; file: string; expanded: string; digest: string };
type Command = (args: string[], options?: { cwd?: string; input?: string }) =>
  { status: number | null; stdout: string; stderr: string };

// Reject links (including broken links) and non-directory ancestors before any traversal.
function inspect(root: string, relative: string) {
  let parent = root;
  for (const part of relative.split('/').slice(0, -1)) {
    parent = join(parent, part);
    const stat = lstatSync(parent, { throwIfNoEntry: false });
    if (!stat) return undefined;
    check(stat.isDirectory(), `Unsafe parent: ${parent}`);
  }
  return lstatSync(join(root, relative), { throwIfNoEntry: false });
}

// Derive paths from fixed destinations and the expanded package, NEVER from receipt text.
// Validate the entire installation before removing even one file. No recursive deletion.
function inventory(root: string, payload: string, receipt: Set<string>, paths: string[]) {
  const files: string[] = [], dirs: string[] = [];
  function visit(relative: string) {
    const source = join(payload, relative), installed = join(root, relative);
    const expected = lstatSync(source), actual = lstatSync(installed);
    check(receipt.has(relative), `Missing receipt entry: ${relative}`);
    check(!actual.isSymbolicLink(), `Linked installation path: ${relative}`);
    const required = 0o004 | (expected.mode & 0o001);
    check(!(actual.mode & 0o7022) && (actual.mode & required) === required, `Unsafe mode: ${relative}`);
    if (expected.isDirectory()) {
      check(actual.isDirectory(), `Expected directory: ${relative}`);
      const entries = readdirSync(source).sort();
      const found = readdirSync(installed).sort();
      check(entries.length === found.length && entries.every((name, i) => name === found[i]),
        `Unexpected directory contents: ${relative}`);
      for (const name of entries) visit(join(relative, name));
      dirs.push(installed); // children first, never shared parents
    } else {
      check(digest(source) === digest(installed), `Installed bytes differ: ${relative}`);
      files.push(installed);
    }
  }
  for (const path of paths) {
    check(inspect(root, path) && inspect(payload, path), `Missing package path: ${path}`);
    visit(path);
  }
  return { files, dirs };
}

// Installer's -dumplog stream need not contain the script service's output.
// Pin the system log before each invocation. Never print its contents or scan old entries.
function conflictEvidence(log: string, diagnostic: string, invoke: () => ReturnType<Command>) {
  let fd: number | undefined;
  try {
    try { fd = openSync(log, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK); }
    catch { /* A direct refusal still suffices if the system log isn't readable. */ }
    const start = fd === undefined ? undefined : fstatSync(fd);
    const result = invoke();
    const matches = (text: string) => text.split('\n').some(line => line.trimEnd().endsWith(diagnostic));
    const direct = matches(result.stdout) || matches(result.stderr);
    let appended = '', state = 'unavailable';
    if (!direct && fd !== undefined && start?.isFile()) {
      const end = lstatSync(log, { throwIfNoEntry: false });
      const count = (end?.size ?? 0) - start.size;
      if (!end || end.dev !== start.dev || end.ino !== start.ino || count < 0) state = 'changed';
      else if (count > 1024 * 1024) state = 'oversized';
      else {
        const bytes = Buffer.alloc(count);
        if (readSync(fd, bytes, 0, count, start.size) !== count) state = 'short read';
        else {
          appended = bytes.toString('utf8');
          state = `${count} new bytes`;
        }
      }
    }
    const source = direct ? 'installer output' : matches(appended) ? 'install.log' : undefined;
    // Only report fixed categories and counts. Installer logs can contain private system data.
    const summary = (text: string) => {
      const signals = ['preinstall', 'refusing to replace unmanaged path', 'package_script_service',
        'package scripts', 'permission denied', 'not permitted', 'not authorized', 'signature', 'failed', 'error'];
      const lower = text.toLowerCase();
      return signals.filter(signal => lower.includes(signal)).join(', ') || 'no known markers';
    };
    return { source, status: result.status, detail: `installer output: ${summary(result.stdout + result.stderr)}; ` +
      `install.log: ${state}, ${summary(appended)}` };
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

// Tests supply a temporary filesystem and a command recorder, never a real installer.
export function verifyLifecycle(root: string, home: string, work: string, candidate: Package, old: Package, run: Command) {
  function exec(args: string[], options?: { cwd?: string; input?: string }) {
    const result = run(args, options);
    const failure = args[0] === sudo[0] ? args[2] : result.stderr.trim();
    check(result.status === 0, `${args[0]} ${args[1]} failed (${result.status}): ${failure}`);
    return result.stdout.trim();
  }
  const path = (relative: string) => join(root, relative);
  const absent = (relative: string) => check(!inspect(root, relative), `Unexpected destination: ${relative}`);
  function receipts() {
    const list = exec([pkgutil, '--pkgs']);
    check(list, 'Could not establish receipt baseline');
    return new Set(list.split('\n'));
  }
  function clean() {
    const ids = receipts();
    check(!ids.has(main) && !ids.has(pod), 'Unexpected DockAir receipt');
    for (const destination of [cli, licenses, app, helpers]) absent(destination);
  }
  clean();
  check(old.version === baseline(candidate.version).version, 'Unexpected upgrade baseline');
  function verified(pkg: Package) {
    check(digest(pkg.file) === pkg.digest, `Installer checksum mismatch: ${pkg.version}`);
    return pkg.file;
  }
  for (const pkg of [candidate, old]) exec([pkgutil, '--expand-full', verified(pkg), pkg.expanded]);
  const state = join(home, '.dockair');
  mkdirSync(state); // refuse pre-existing user data
  const marker = join(state, 'installer-check');
  writeFileSync(marker, randomUUID(), { flag: 'wx' });
  const saved = digest(marker);
  const preserved = () => check(lstatSync(state).isDirectory() && digest(marker) === saved, 'User state changed');
  const choices = join(work, 'helpers.plist');
  writeFileSync(choices, `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><array><dict><key>choiceIdentifier</key><string>${pod}</string>
<key>choiceAttribute</key><string>selected</string><key>attributeSetting</key><integer>1</integer>
</dict></array></plist>`, { flag: 'wx' });

  // Require the actual preinstall diagnostic, not just an arbitrary Installer error.
  function conflict(relative: string, linked: boolean) {
    const file = verified(candidate);
    const target = path(relative);
    const sentinel = join(target, 'unmanaged');
    if (linked) exec([...sudo, '/bin/ln', '-s', marker, target]);
    else exec([...sudo, '/bin/mkdir', target, sentinel]);
    const before = lstatSync(target);
    const child = linked ? undefined : lstatSync(sentinel);
    const diagnostic = `DockAir: refusing to replace unmanaged path: ${linked ? '/' : ''}${relative}`;
    const result = conflictEvidence(path('var/log/install.log'), diagnostic, () =>
      run([...sudo, installer, '-dumplog', '-pkg', file, '-target', root]));
    check(result.status === 1 && result.source,
      `Missing preinstall refusal for ${relative} (status ${result.status}); ${result.detail}`);
    preserved();
    const after = lstatSync(target);
    check(before.ino === after.ino && before.dev === after.dev, `Installer replaced ${relative}`);
    if (linked) {
      check(after.isSymbolicLink() && readlinkSync(target) === marker, 'Conflict link changed');
      exec([...sudo, '/bin/rm', target]);
    } else {
      check(after.isDirectory() && child?.ino === lstatSync(sentinel).ino, 'Unmanaged app changed');
      exec([...sudo, '/bin/rmdir', sentinel, target]);
    }
    clean();
    console.log(`Verified preinstall refusal: ${relative} (${result.source})`);
  }
  conflict(app, false);
  conflict(cli, true);

  function installed(pkg: Package, withHelpers: boolean) {
    preserved();
    const ids = receipts();
    check(ids.has(main) && ids.has(pod) === withHelpers, 'Wrong installed components');
    function component(id: string, name: string, paths: string[]) {
      const input = exec([pkgutil, '--pkg-info-plist', id]);
      check(exec(['/usr/bin/plutil', '-extract', 'pkg-version', 'raw', '-'], { input }) === pkg.version,
        `Wrong receipt version for ${id}`);
      const entries = new Set(exec([pkgutil, '--files', id]).split('\n'));
      return inventory(root, join(pkg.expanded, name, 'Payload'), entries, paths);
    }
    const paths = pkg === old ? [cli, licenses] : [cli, licenses, app];
    const primary = component(main, 'component.pkg', paths);
    if (pkg === old) absent(app);
    if (!withHelpers) absent(helpers);
    const optional = withHelpers ? component(pod, 'helpers.pkg', [helpers]) : undefined;
    return { primary, optional };
  }

  function install(pkg: Package, withHelpers = false) {
    const selection = withHelpers ? ['-applyChoiceChangesXML', choices] : [];
    exec([...sudo, installer, '-pkg', verified(pkg), ...selection, '-target', root]);
    installed(pkg, withHelpers);
    if (pkg !== old) exec(['/bin/bash', 'scripts/release/verify-desktop.sh', path(app), pkg.version]);
    check(exec([path(cli), '--version']) === pkg.version, 'Wrong installed CLI version');
    if (withHelpers) {
      console.log(exec(['/usr/bin/shasum', '-a', '256', '-c', 'SHA256SUMS'], { cwd: path(helpers) }));
      exec(['/bin/test', '-x', path(`${helpers}/PodSupervisor`)]);
    }
    // Revalidate after running the installed command, before overwriting or deleting anything.
    const trees = installed(pkg, withHelpers);
    console.log(`Verified ${pkg.version}: ${pkg === old ? 'previous CLI' : 'Desktop and CLI'}, helpers=${withHelpers}`);
    return trees;
  }

  function remove({ primary, optional }: ReturnType<typeof install>) {
    for (const [id, tree] of [[pod, optional], [main, primary]] as const) {
      if (!tree) continue;
      exec([...sudo, '/bin/rm', ...tree.files]);
      exec([...sudo, '/bin/rmdir', ...tree.dirs]);
      for (const destination of id === pod ? [helpers] : [cli, licenses, app]) absent(destination);
      exec([...sudo, pkgutil, '--forget', id]);
    }
    clean();
    preserved();
    console.log('Verified package removal and preservation of the user marker');
  }
  clean();
  install(candidate);
  remove(install(candidate, true));
  install(old);
  remove(install(candidate));
}

if (import.meta.main) {
  const env = process.env;
  requireHosted(env, process.platform, process.arch);
  const run: Command = ([command, ...args], options) => {
    const result = spawnSync(command, args, { ...options, encoding: 'utf8' });
    if (result.error) throw result.error;
    return result;
  };
  const os = run(['/usr/bin/sw_vers', '-productVersion']);
  check(os.status === 0 && os.stdout.startsWith('26.'), 'Expected macOS 26');
  const version = env.VERSION ?? '';
  const pin = baseline(version);
  const names = readdirSync('dist').filter(name => name.endsWith('.pkg'));
  const base = `DockAir-${version}-macos-arm64`;
  check(names.length === 1 && [`${base}.pkg`, `${base}-unsigned.pkg`].includes(names[0]), 'Unexpected installer');
  const sums = readFileSync('dist/SHA256SUMS', 'utf8').split('\n');
  const entry = sums.filter(line => line.slice(66) === names[0]);
  check(entry.length === 1 && /^[a-f0-9]{64} [ *]/i.test(entry[0]), 'Missing installer checksum');
  const work = mkdtempSync(join(tmpdir(), 'dockair-installation-'));
  const previous = `DockAir-${pin.version}-macos-arm64-unsigned.pkg`;
  const file = join(work, previous);
  const url = `https://github.com/fiztoz/dockair/releases/download/v${pin.version}/${previous}`;
  const download = run(['/usr/bin/curl', '-q', '-fsSL', '--proto', '=https', '--proto-redir', '=https', '-o', file, url]);
  check(download.status === 0, `Cannot download pinned ${pin.version} installer`);
  verifyLifecycle('/', homedir(), work,
    { version, file: resolve('dist', names[0]), digest: entry[0].slice(0, 64).toLowerCase(), expanded: join(work, 'candidate') },
    { ...pin, file, expanded: join(work, 'previous') }, run);
}
