import { expect, test } from 'bun:test';
import { createHash } from 'node:crypto';
import {
  appendFileSync, chmodSync, existsSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readFileSync,
  renameSync, rmdirSync, rmSync,
  symlinkSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { baseline, requireHosted, verifyLifecycle } from '../release/verify-installation';

const main = 'io.github.fiztoz.dockair';
const pod = `${main}.pod`;
const cli = 'usr/local/bin/dockair';
const app = 'Applications/DockAir.app';
const desktop = `${app}/Contents/MacOS/DockAir`;
const license = 'usr/local/share/doc/dockair/licenses/LICENSE';
const supervisor = 'usr/local/libexec/dockair-pod/PodSupervisor';

test('require the disposable arm64 GitHub runner and a known older release', () => {
  const env = { GITHUB_ACTIONS: 'true', GITHUB_REPOSITORY: 'fiztoz/dockair', HOST_KIND: 'github-hosted' };
  requireHosted(env, 'darwin', 'arm64');
  for (const key of Object.keys(env)) {
    expect(() => requireHosted({ ...env, [key]: '' }, 'darwin', 'arm64')).toThrow('Refusing');
  }
  expect(() => requireHosted({ ...env, HOST_KIND: 'self-hosted' }, 'darwin', 'arm64')).toThrow('Refusing');
  expect(() => requireHosted(env, 'linux', 'arm64')).toThrow('Refusing');
  expect(() => requireHosted(env, 'darwin', 'x64')).toThrow('Refusing');
  expect(baseline('0.26.0')).toEqual({ version: '0.25.0', digest: '4a399ec8fe68ef9b094ee2b4d300710af2e8326e0e330c9f55d5d9bcb53b60de' });
  expect(baseline('0.27.0')).toEqual({ version: '0.26.0', digest: 'b9e01f84b18935e0ba54247fb57c776ef7f50d63b76d1baf227bdcd6b39c45d2' });
  expect(() => baseline('0.27.1')).toThrow('Pin');
});

// No subprocesses: model Installer, the two receipts and file operations inside one temporary tree.
function simulate(fault = '') {
  const work = mkdtempSync(join(tmpdir(), 'dockair-lifecycle-'));
  const root = join(work, 'volume'), home = join(work, 'home');
  const path = (relative: string) => join(root, relative);
  const events: string[] = [];
  const log = path('var/log/install.log');
  const refusal = 'DockAir: refusing to replace unmanaged path: ';
  function fixture(version: string) {
    const file = join(work, version + '.pkg');
    writeFileSync(file, version);
    return { version, file, expanded: join(work, version), digest: createHash('sha256').update(version).digest('hex') };
  }
  const candidate = fixture('0.27.0'), old = fixture('0.26.0');
  const receipts = new Map<string, Set<string>>();
  let version = '';
  const marker = join(home, '.dockair/installer-check');
  function payload(dir: string, file: string, value: string, entries: Set<string>) {
    const full = join(dir, file);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, value);
    chmodSync(full, file === license ? 0o644 : 0o755);
    for (let p = dirname(file); p !== '.'; p = dirname(p)) {
      chmodSync(join(dir, p), 0o755);
      entries.add(p);
    }
    entries.add(file);
  }
  const ok = (stdout = '') => ({ status: 0, stdout, stderr: '' });
  const run: Parameters<typeof verifyLifecycle>[5] = (argv, options) => {
    const privileged = argv[0] === '/usr/bin/sudo';
    if (privileged) expect(argv[1]).toBe('-n');
    const [command, ...args] = argv.slice(privileged ? 2 : 0);
    if (command === '/usr/sbin/pkgutil') {
      const [action, id] = args;
      if (action === '--pkgs') return ok(['other.package', ...receipts.keys()].join('\n'));
      if (action === '--expand-full') {
        const pkg = id === old.file ? old : candidate;
        const dir = join(args[2], 'component.pkg/Payload');
        for (const name of pkg === old ? [cli, license] : [cli, license, desktop]) {
          payload(dir, name, pkg.version, new Set());
        }
        if (pkg === candidate) payload(join(args[2], 'helpers.pkg/Payload'), supervisor, pkg.version, new Set());
        return ok();
      }
      if (action === '--files') return ok([...receipts.get(id)!, '../../unrelated'].join('\n'));
      if (action === '--pkg-info-plist') return ok(version);
      if (action === '--forget') {
        expect(privileged).toBe(true);
        expect(existsSync(path(id === pod ? supervisor : cli))).toBe(false);
        events.push(`forget ${id}`);
        if (fault !== 'stuck receipt') receipts.delete(id);
        return ok();
      }
    }
    if (command === '/usr/sbin/installer') {
      expect(privileged).toBe(true);
      expect(args.slice(-2)).toEqual(['-target', root]);
      const file = args[args.indexOf('-pkg') + 1];
      if (args.includes('-dumplog')) {
        expect(file).toBe(candidate.file);
        const destination = existsSync(path(app)) ? app : '/' + cli;
        events.push(`refuse ${destination}`);
        if (fault === 'alter marker') writeFileSync(marker, 'changed');
        const message = `installd[12]: ./preinstall: ${refusal}${destination}\n`;
        if (fault === 'rotated') renameSync(log, log + '.old');
        if (fault === 'truncated') writeFileSync(log, '');
        if (fault === 'wrong path') appendFileSync(log, message.trimEnd() + '.other\n');
        if (fault === 'oversized') appendFileSync(log, 'x'.repeat(1024 * 1024) + '\n');
        const append = ['log only', 'rotated', 'truncated', 'oversized', 'linked log', 'log success', 'log signal'];
        if (append.includes(fault)) appendFileSync(log, message);
        if (append.includes(fault) || ['stale', 'wrong path', 'absent log'].includes(fault)) {
          return { status: fault === 'log signal' ? null : fault === 'log success' ? 0 : 1,
            stdout: '', stderr: 'installer: The install failed. private-fixture-value' };
        }
        return { status: fault === 'success' ? 0 : 1, stdout: '', stderr: fault === 'unrelated' ? 'disk error' : message };
      }
      const selected = args.includes('-applyChoiceChangesXML');
      if (selected) expect(readFileSync(args[args.indexOf('-applyChoiceChangesXML') + 1], 'utf8')).toContain(pod);
      const from = receipts.has(main) ? version : 'clean';
      version = file === old.file ? old.version : candidate.version;
      events.push(`${from} -> ${version}${selected ? ' + pod' : ''}`);
      const entries = new Set<string>();
      for (const name of file === old.file ? [cli, license] : [cli, license, desktop]) {
        payload(root, name, version, entries);
      }
      receipts.set(main, entries);
      if (selected) {
        const optional = new Set<string>();
        payload(root, supervisor, version, optional);
        receipts.set(pod, optional);
        if (fault === 'receipt gap') entries.delete(desktop);
        if (fault === 'foreign') writeFileSync(path(`${app}/other`), 'foreign');
        if (fault === 'unsafe mode') chmodSync(path(license), 0o666);
        if (fault === 'hard link') linkSync(path(license), join(work, 'second-name'));
        if (fault === 'nested link') {
          unlinkSync(path(license));
          symlinkSync(marker, path(license));
        }
      }
      return ok();
    }
    if (command === '/usr/bin/plutil') return ok(options?.input);
    if (command === '/bin/bash') {
      expect(args).toEqual(['scripts/release/verify-desktop.sh', path(app), candidate.version]);
      return ok();
    }
    if (command === path(cli)) {
      expect(args).toEqual(['--version']);
      if (fault === 'late change' && receipts.has(pod)) writeFileSync(path(license), 'new bytes');
      return ok(version);
    }
    if (command === '/usr/bin/shasum') {
      expect(options?.cwd).toBe(dirname(path(supervisor)));
      expect(args).toEqual(['-a', '256', '-c', 'SHA256SUMS']);
      events.push('checksums');
      return ok('PodSupervisor: OK');
    }
    if (command === '/bin/test') {
      expect(args).toEqual(['-x', path(supervisor)]);
      return ok();
    }
    expect(privileged).toBe(true);
    if (command === '/bin/ln') {
      expect(args).toEqual(['-s', marker, path(cli)]);
      symlinkSync(marker, path(cli));
      return ok();
    }
    for (const file of args) {
      expect(resolve(file).startsWith(root + '/')).toBe(true);
      if (command === '/bin/mkdir') mkdirSync(file);
      else if (command === '/bin/rmdir') {
        if (file === dirname(path(supervisor))) {
          if (fault === 'partial removal') return { ...ok(), status: 1 };
          if (fault === 'directory remains') return ok();
        }
        rmdirSync(file);
      } else if (command === '/bin/rm') unlinkSync(file);
      else throw new Error(`Unexpected command: ${command}`);
    }
    return ok();
  };
  try {
    for (const dir of [home, path('usr/local/bin'), path('Applications')]) mkdirSync(dir, { recursive: true });
    mkdirSync(dirname(log), { recursive: true });
    writeFileSync(log, `old: ${refusal}${app}\nold: ${refusal}/${cli}\n`);
    if (fault === 'linked log') {
      renameSync(log, log + '.real');
      symlinkSync(log + '.real', log);
    }
    if (fault === 'absent log' || fault === 'direct only') unlinkSync(log);
    if (fault === 'broken link') symlinkSync('missing', path(cli));
    if (fault === 'linked parent') symlinkSync('missing', path('usr/local/share'));
    if (fault === 'prior receipt') receipts.set(pod, new Set());
    if (fault === 'old digest') writeFileSync(old.file, 'not the release');
    if (fault === 'candidate digest') writeFileSync(candidate.file, 'modified');
    verifyLifecycle(root, home, work, candidate, old, run);
    expect(receipts.size).toBe(0);
    expect(existsSync(marker)).toBe(true);
    expect(existsSync(path('usr/local/bin'))).toBe(true);
    expect(existsSync(path('Applications'))).toBe(true);
    return events;
  } finally {
    try {
      if (['receipt gap', 'foreign', 'unsafe mode', 'late change', 'hard link', 'nested link'].includes(fault)) {
        expect(lstatSync(path(supervisor)).isFile()).toBe(true);
        expect(lstatSync(path(cli)).isFile()).toBe(true);
        expect(events.some(e => e.startsWith('forget'))).toBe(false);
      }
      if (fault === 'partial removal' || fault === 'directory remains') {
        expect(receipts.has(pod) && receipts.has(main)).toBe(true);
        expect(existsSync(path(cli))).toBe(true);
      }
    } finally {
      rmSync(work, { recursive: true });
    }
  }
}

test('verify both package choices, removal and an in-place previous-version upgrade', () => {
  expect(simulate()).toEqual([
    `refuse ${app}`, `refuse /${cli}`, 'clean -> 0.27.0', '0.27.0 -> 0.27.0 + pod', 'checksums',
    `forget ${pod}`, `forget ${main}`, 'clean -> 0.26.0', '0.26.0 -> 0.27.0', `forget ${main}`,
  ]);
});

test('accept only a fresh matching Installer log refusal when -dumplog omits the script output', () => {
  expect(simulate('log only')).toEqual(simulate('direct only'));
});

for (const fault of ['stale', 'rotated', 'truncated', 'wrong path', 'log success', 'log signal',
  'absent log', 'linked log', 'oversized']) {
  test(`reject ${fault} log evidence without printing private diagnostics`, () => {
    let message = '';
    try { simulate(fault); } catch (error) { message = String(error); }
    expect(message).toContain('Missing preinstall refusal');
    expect(message).toContain('installer output: failed');
    if (fault === 'wrong path') expect(message).toContain('preinstall, refusing to replace unmanaged path');
    if (fault === 'oversized') expect(message).toContain('install.log: oversized');
    if (fault === 'linked log' || fault === 'absent log') expect(message).toContain('install.log: unavailable');
    expect(message).not.toContain('private-fixture-value');
    expect(message).not.toContain('old:');
  });
}

for (const [fault, reason] of [
  ['prior receipt', 'Unexpected DockAir receipt'], ['broken link', 'Unexpected destination'],
  ['linked parent', 'Unsafe parent'], ['candidate digest', 'Installer checksum mismatch: 0.27.0'],
  ['old digest', 'Installer checksum mismatch: 0.26.0'], ['success', 'Missing preinstall refusal'],
  ['unrelated', 'Missing preinstall refusal'], ['alter marker', 'User state changed'],
  ['receipt gap', 'Missing receipt entry'], ['foreign', 'Unexpected directory contents'],
  ['unsafe mode', 'Unsafe mode'], ['late change', 'Installed bytes differ'],
  ['hard link', 'Not a standalone regular file'], ['nested link', 'Linked installation path'],
  ['partial removal', 'failed (1)'], ['directory remains', 'Unexpected destination'],
  ['stuck receipt', 'Unexpected DockAir receipt'],
]) {
  test(`stop installer verification on ${fault}`, () => expect(() => simulate(fault)).toThrow(reason));
}
