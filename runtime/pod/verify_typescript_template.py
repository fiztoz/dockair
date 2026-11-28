"""Verify the pinned official TypeScript Dev Container with CLI and optional VS Code.

Requires the public template registry and the staged ARM64 template image. Uses a
private gateway and profile. No package installation or compiler network is needed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile

from verification_gateway import require, run, serve
from verify_pod_editor import verify_editor
from verify import cached_manifest, image_defaults

ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / 'examples/devcontainers/node_modules/@devcontainers/cli/devcontainer.js'
TEMPLATE = 'ghcr.io/devcontainers/templates/typescript-node@sha256:9d384030f856ebeab5d80d2db070dea0e7a0b51e68c5d1b2504df277ee425c4b'
IMAGE = 'mcr.microsoft.com/devcontainers/typescript-node:4-24-trixie'
STORE = Path.home() / 'Library/Application Support/com.apple.container'


def verify(work, binary, cli, editor):
    workspace = work / 'project'
    workspace.mkdir()
    config = work / 'docker-config'
    config.mkdir()
    (config / 'cli-plugins').mkdir()
    (config / 'config.json').write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ('PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG') if k in os.environ}
    env.update(DOCKER_CONFIG=str(config), DOCKER_HOST='unix://' + str(work / 'docker.sock'),
               DOCKAIR_HOME=str(work / 'state'), DOCKAIR_DEFAULT_NETWORK_ANCHOR='0', PYTHONDONTWRITEBYTECODE='1')

    def dev(*args, timeout=180):
        with (work / 'devcontainer.log').open('ab') as log:
            result = subprocess.run(['node', str(cli), *map(str, args)], env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=log, timeout=timeout)
        require(result.returncode == 0, f'devcontainer {args[0]} exited {result.returncode}: '
                + result.stdout.decode(errors='replace')[-1000:])
        with (work / 'devcontainer-stdout.log').open('ab') as log:
            log.write(result.stdout)
        return result.stdout.decode().strip()

    applied = json.loads(dev('templates', 'apply', '--workspace-folder', workspace,
                             '--template-id', TEMPLATE, '--template-args', '{}'))
    require('./.devcontainer/devcontainer.json' in applied['files'], 'Template did not render its config')
    path = workspace / '.devcontainer/devcontainer.json'
    original = path.read_bytes()
    require(hashlib.sha256(original).hexdigest() ==
            '14cf2b4abf1561a20c0e731bb6b3d997d3ef48c9765239a9089b93df344dc722',
            'Unexpected rendered upstream configuration')
    effective = original
    if editor:
        image_line = ('"image": "' + IMAGE + '"').encode()
        require(original.count(image_line) == 1, 'Unexpected upstream image declaration')
        effective = original.replace(image_line, image_line + b',\n\t"runArgs": ["--memory=2g"]')
        path.write_bytes(effective)
        require(effective.replace(image_line + b',\n\t"runArgs": ["--memory=2g"]', image_line) == original,
                'The editor configuration differs beyond the memory setting')
    marker = secrets.token_hex(16)
    (workspace / 'proof.ts').write_text('export function greet(name: string): string { return "hello " + name; }\n')
    (workspace / '.dockair-typescript-task.sh').write_text(
        '#!/bin/sh\nset -eu\ndate -u +%FT%TZ > "$2.entry"\n'
        'tsc --strict --target ES2020 --module commonjs --outDir out "$1"\n'
        'node "out/$(basename "$1" .ts).js" > "$2"\nid -un >> "$2"\nid -u >> "$2"\n')
    (workspace / 'proof.test.cjs').write_text("const {test} = require('node:test');\n"
        "const assert = require('node:assert/strict');\n"
        "const {greet} = require('./out/proof.js');\n"
        "test('compiled TypeScript', () => assert.equal(greet('" + marker + "'), 'hello " + marker + "'));\n")
    def docker(*args):
        return run(['docker', *map(str, args)], env, timeout=180).stdout.decode()
    def inventory():
        def rows(*args):
            return json.loads(run(['container', *args, '--format', 'json'], env).stdout)
        return (sorted((r.get('id') or r['configuration']['id'],
                        r['status']['state'] if isinstance(r['status'], dict) else r['status'])
                       for r in rows('list', '--all')),
                sorted(r['id'] for r in rows('network', 'list')),
                sorted(r.get('id') or r['name'] for r in rows('volume', 'list')),
                sorted((r['configuration']['name'], r['configuration']['descriptor']['digest'])
                       for r in rows('image', 'list')))
    def exec_cmd(command):
        return dev('exec', '--workspace-folder', workspace, '--user-data-folder', work / 'devcontainer-data',
                   'sh', '-ec', command, timeout=180)
    def check():
        version = exec_cmd('test "$(id -un)" = node && test "$(id -u)" != 0 && '
                           'uname -m && node --version && tsc --version')
        require('aarch64' in version and 'Version ' in version, 'Unexpected toolchain or architecture')
        output = exec_cmd('tsc --strict --target ES2020 --module commonjs --outDir out proof.ts && '
                          'node --test --test-reporter=tap proof.test.cjs')
        require('# fail 0' in output and '# pass 1' in output, 'TypeScript test did not pass')
        require(path.read_bytes() == effective, 'Workspace config changed during the run')
        return version
    selected = ['--filter', 'label=devcontainer.local_folder=' + str(workspace)]
    image_prefix = 'vsc-' + workspace.name.lower() + '-' + hashlib.sha256(str(workspace).encode()).hexdigest()
    receipt = {'template': TEMPLATE, 'image': IMAGE, 'config_sha256': hashlib.sha256(original).hexdigest()}
    image_state = json.loads((STORE / 'state.json').read_bytes())
    digest, manifest = cached_manifest(STORE, image_state, IMAGE)
    defaults = image_defaults(STORE, manifest, IMAGE)
    receipt['image_manifest'] = digest
    receipt['image_index'] = image_state[IMAGE]['digest']
    receipt['image_metadata'] = defaults.get('Labels', {}).get('devcontainer.metadata')
    metadata = json.loads(receipt['image_metadata'] or '[]')
    require(any(entry.get('remoteUser') == 'node' for entry in metadata),
            'Staged image does not select node as its remote user')
    before = inventory()
    with serve(work, env, binary):
        require(not docker('ps', '-aq', *selected).strip(), 'Workspace label already exists')
        require(not any(ref.startswith(image_prefix + ':') for ref in
                        docker('image', 'ls', '--format', '{{.Repository}}:{{.Tag}}').split()),
                'Workspace image prefix already exists')
        if editor:
            require('vscode' not in docker('volume', 'ls', '-q').split(), 'Editor cache name already exists')
        try:
            if editor:
                def during_editor():
                    ids = docker('ps', '-q', *selected).split()
                    require(len(ids) == 1, 'Expected one editor container')
                    receipt['container'] = ids[0]
                    receipt['toolchain'] = check()
                receipt['editor'] = verify_editor(work, workspace, None, env, during_editor, reopen=True,
                                                   expected_user='node', typescript_task=True)
            else:
                opened = json.loads(dev('up', '--workspace-folder', workspace,
                                        '--user-data-folder', work / 'devcontainer-data', timeout=900))
                require(opened.get('outcome') == 'success' and opened.get('remoteUser') == 'node',
                        'Expected a non-root workspace')
                receipt['container'] = opened['containerId']
                receipt['toolchain'] = check()
            inspected, = json.loads(docker('inspect', receipt['container']))
            if editor:
                require(inspected['HostConfig']['Memory'] == 2 * 1024**3,
                        'Editor did not receive the requested 2 GiB memory limit')
                receipt['memory_bytes'] = inspected['HostConfig']['Memory']
            actual_ref = inspected['Config']['Image']
            receipt['image_id'] = inspected['Image']
            if actual_ref == IMAGE:
                require(receipt['image_id'] in (digest, receipt['image_index']),
                        'Container image differs from staged image descriptor')
            else:
                require(actual_ref.startswith(image_prefix + ':'), 'Unexpected derived image reference')
                base, = json.loads(docker('image', 'inspect', IMAGE))
                derived, = json.loads(docker('image', 'inspect', actual_ref))
                layers = base['RootFS']['Layers']
                require(layers and derived['RootFS']['Layers'][:len(layers)] == layers and
                        derived['Id'] == receipt['image_id'], 'Derived image does not retain staged base layers')
            receipt['container_image'] = actual_ref
        finally:
            ids = docker('ps', '-aq', *selected).split()
            for ident in ids:
                docker('rm', '--force', '--volumes', ident)
            require(not docker('ps', '-aq', *selected).strip(), 'Workspace container survived cleanup')
            for ref in docker('image', 'ls', '--format', '{{.Repository}}:{{.Tag}}').split():
                if ref.startswith(image_prefix + ':'):
                    docker('image', 'rm', '--no-prune', ref)
            if editor and 'vscode' in docker('volume', 'ls', '-q').split():
                volume, = json.loads(docker('volume', 'inspect', 'vscode'))
                require(Path(volume['Mountpoint']).resolve(strict=True).parent ==
                        (work / 'state/volumes/vscode').resolve(strict=True), 'Unexpected editor volume')
                docker('volume', 'rm', 'vscode')
    require(inventory() == before, 'Native resource inventory changed')
    return dict(receipt, cleanup=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dockair', type=Path, default=ROOT / 'bin/dockair')
    parser.add_argument('--cli', type=Path, default=CLI)
    parser.add_argument('--editor', action='store_true')
    args = parser.parse_args()
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', args.dockair], check=True)
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(128 + signum))
    work = Path(tempfile.mkdtemp(prefix='da-ts-', dir='/private/tmp'))
    try:
        result = verify(work, args.dockair.absolute(), args.cli.resolve(strict=True), args.editor)
    except BaseException:
        print('Private diagnostics retained in', work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))
