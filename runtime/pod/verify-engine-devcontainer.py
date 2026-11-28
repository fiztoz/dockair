#!/usr/bin/env python3
"""Cold acceptance test for the original Python/PostgreSQL Dev Container template.

Requires a signed DockAir, Docker Compose/buildx, the Dev Containers CLI, a
working build setup and a locally cached postgres:latest. This test does not
stage images or create a builder. It leaves diagnostics on failure.
"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from verification_gateway import require, serve
from verify import PACKAGE, cached_manifest

ROOT = PACKAGE.parents[1]
CLI = ROOT / 'examples/devcontainers/node_modules/@devcontainers/cli/devcontainer.js'
REVISION = '21724ab04e0d7c580070c693f707105e33fc246c'
COMPOSE = '.devcontainer/docker-compose.yml'
CONFIG = '.devcontainer/devcontainer.json'
DOCKERFILE = '.devcontainer/Dockerfile'
SQL = '''import json,os,sys
sys.path.insert(0, '/workspaces/project')
os.environ.update(PGHOST='127.0.0.1',PGUSER='postgres',PGDATABASE='postgres',PGPASSWORD='postgres')
from stackdb import connect_postgres
with connect_postgres() as db: print(json.dumps(db.execute(sys.argv[1],sys.argv[2:])))
'''


def add_rebuild_bind(compose, source):
    """Add a long-form read-only bind to the existing upstream app volumes list."""
    text = compose.read_text()
    app = re.search(r"(?m)^  app:[ \t]*(?:#.*)?$", text)
    require(app, 'Missing upstream app service')
    end = re.search(r"(?m)^  [A-Za-z0-9_.-]+:[ \t]*(?:#.*)?$|^[^\s#]", text[app.end():])
    app_end = app.end() + end.start() if end else len(text)
    volumes = list(re.finditer(r"(?m)^    volumes:[ \t]*(?:#.*)?$", text[app.end():app_end]))
    require(len(volumes) == 1, 'Expected one upstream app volumes list')
    position = app.end() + volumes[0].end()
    insertion = ('\n      - type: bind\n        source: ' + json.dumps(str(source)) +
                 '\n        target: /dockair-rebuild-bind\n        read_only: true')
    compose.write_text(text[:position] + insertion + text[position:])


def verify(work, binary, template, cli, project, editor=False, rebuild=False, live_follower=False,
           rebuild_bind=False):
    source = template / 'src/postgres'
    require(subprocess.check_output(['git', '-C', str(template), 'rev-parse', 'HEAD'], text=True).strip() == REVISION,
            'Template checkout is not at the pinned upstream revision')
    originals = {}
    for path in (COMPOSE, CONFIG, DOCKERFILE, 'devcontainer-template.json'):
        data = subprocess.check_output(['git', '-C', str(template), 'show', REVISION + ':src/postgres/' + path])
        require((source / path).read_bytes() == data, 'Modified upstream input: ' + path)
        originals[path] = data
    meta = json.loads(originals['devcontainer-template.json'])
    require(meta['options']['imageVariant']['default'] == '3.15-trixie', 'Unexpected upstream template default')
    token = b'${templateOption:imageVariant}'
    require(originals[DOCKERFILE].count(token) == 1, 'Unexpected Dockerfile template option')
    checkout = work / 'shared/project'
    shutil.copytree(source, checkout, symlinks=False)
    (checkout / DOCKERFILE).write_bytes(originals[DOCKERFILE].replace(token, b'3.15-trixie'))
    shutil.copyfile(ROOT / 'examples/compose-stack/bootstrap/stackdb.py', checkout / 'stackdb.py')
    require(re.fullmatch(r'[a-z0-9][a-z0-9_-]*', project), 'Invalid Compose project name')
    plugins = work / 'docker-config/cli-plugins'
    plugins.mkdir(parents=True)
    for name in ('docker-compose', 'docker-buildx'):
        tool = shutil.which(name)
        require(tool, 'Put ' + name + ' on PATH')
        (plugins / name).symlink_to(tool)
    (plugins.parent / 'config.json').write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ('PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG', 'DEVELOPER_DIR',
                                       'BUILDX_BUILDER') if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST='unix://' + str(work / 'docker.sock'),
               DOCKAIR_HOME=str(work / 'state'),
               DOCKAIR_ENGINE_POD_PROJECT=project, COMPOSE_PROJECT_NAME=project,
               DOCKAIR_DEFAULT_NETWORK_ANCHOR='0', PYTHONDONTWRITEBYTECODE='1')
    store = Path.home() / 'Library/Application Support/com.apple.container'
    db_manifest = cached_manifest(store, json.loads((store / 'state.json').read_bytes()),
                                  'docker.io/library/postgres:latest')[0]

    def run(args, timeout=180, check=True, input=None):
        p = subprocess.run([str(a) for a in args], cwd=checkout, env=env, capture_output=True,
                           input=input, stdin=subprocess.DEVNULL if input is None else None, timeout=timeout)
        if check and p.returncode:
            raise RuntimeError(f'{args[0]} exited {p.returncode}: ' + (p.stderr + p.stdout).decode(errors='replace')[-3000:])
        return p

    def docker(*args, **kwargs):
        return run(['docker', *args], **kwargs)

    def compose(*args, **kwargs):
        return docker('compose', '-p', project, '-f', checkout / COMPOSE, *args, **kwargs)

    def dev(*args, **kwargs):
        return run(['node', cli, *args], **kwargs)

    def remaining():
        selector = 'label=com.docker.compose.project=' + project
        return [docker(*args, '-q', '--filter', selector).stdout.strip() for args in
                (('ps', '-a'), ('network', 'ls'), ('volume', 'ls'))]

    image_name = project + '-app:latest'
    image_ref = 'docker.io/library/' + image_name
    def image_descriptor():
        return json.loads((store / 'state.json').read_bytes()).get(image_ref)

    clean = False
    owns_project = False
    built_image = None
    app = None
    editor_proof = {}
    follower_proof = {}
    cache_was_absent = False
    cache_marker = None

    def volume_names():
        return docker('volume', 'ls', '-q').stdout.decode().splitlines()

    def clean_project():
        nonlocal built_image, cache_marker
        # Compose may finish its build and fail at create, before the app has an inspectable ID.
        if image_descriptor() is not None and image_descriptor() != built_image:
            candidate = image_descriptor()
            result = docker('image', 'inspect', image_ref, check=False)
            if result.returncode == 0:
                details, = json.loads(result.stdout)
                labels = details['Config'].get('Labels') or {}
                if (details['Id'] == candidate['digest'] and labels.get('com.docker.compose.project') == project
                        and labels.get('com.docker.compose.service') == 'app'):
                    built_image = candidate
        compose('down', '-v', '--remove-orphans', timeout=240)
        require(not any(remaining()), 'Compose down -v left project resources')
        pins = work / 'state/engine-images' / project
        require(not pins.exists() or not any(pins.iterdir()), 'Compose down -v retained container image pins')
        has_cache = cache_was_absent and 'vscode' in volume_names()
        require(not cache_marker or has_cache, 'Compose down -v removed the external editor cache')
        if has_cache:
            cache, = json.loads(docker('volume', 'inspect', 'vscode').stdout)
            location = Path(cache['Mountpoint']).resolve(strict=True)
            require(cache['Name'] == 'vscode' and location.parent == (work / 'state/volumes/vscode').resolve(),
                    'Editor cache is outside this new gateway')
            if cache_marker:
                require((location / cache_marker).read_text() == cache_marker, 'Editor cache contents changed on down -v')
            docker('volume', 'rm', 'vscode')
            require('vscode' not in volume_names(), 'Editor cache survived removal')
            cache_marker = None
        if image_descriptor() is not None:
            require(built_image is not None and image_descriptor() == built_image, 'Could not verify the built image before cleanup')
            docker('image', 'rm', '--no-prune', image_ref)
            require(image_descriptor() is None, 'Built image tag survived cleanup')

    def check_workspace(remote_user, expected_app=None):
        nonlocal app, built_image, cache_marker
        config_label = 'devcontainer.config_file=' + str(checkout / CONFIG)
        folder_label = 'devcontainer.local_folder=' + str(checkout)
        discovered = docker('ps', '-aq', '--no-trunc', '--filter', 'label=' + folder_label,
                            '--filter', 'label=' + config_label).stdout.decode().splitlines()
        require(len(discovered) == 1 and (expected_app is None or discovered == [expected_app]),
                'Workspace labels did not discover exactly the expected container')
        app, = discovered
        record, = json.loads(docker('inspect', app).stdout)
        require(record['Config']['Labels'].get('com.docker.compose.project') == project and
                record['Config']['Labels'].get('com.docker.compose.service') == 'app', 'Wrong app identity')
        descriptor = image_descriptor()
        require(descriptor and record['Image'] == descriptor['digest'], 'App did not use the newly built image')
        built_image = descriptor
        db = compose('ps', '-q', 'db').stdout.decode().strip()
        require(record['HostConfig']['NetworkMode'] == 'container:' + db, 'Missing shared database network')
        if editor:
            caches = [m for m in record['Mounts'] if m['Destination'] == '/vscode']
            require(len(caches) == 1 and caches[0]['Type'] == 'volume' and caches[0]['Name'] == 'vscode'
                    and caches[0]['RW'], 'Missing the default writable VS Code cache volume')
            marker_name = '.dockair-proof-' + secrets.token_hex(16)
            docker('exec', '--user', '0', app, 'sh', '-ec', 'printf %s "$1" > "/vscode/$1"', 'sh', marker_name)
            cache_marker = marker_name
        def execute(*args, **kwargs):
            if editor:
                return docker('exec', '--user', remote_user, '--workdir', '/workspaces/project', app, *args, **kwargs)
            return dev('exec', '--workspace-folder', checkout, '--log-level', 'debug', *args, **kwargs)
        marker = secrets.token_hex(16)
        (checkout / 'host-edit').write_text(marker)
        execute('sh', '-ec', 'test "$(id -u)" != 0; test "$(cat host-edit)" = "$1"; cp host-edit cli-save',
                'sh', marker)
        require((checkout / 'cli-save').read_text() == marker, 'Non-root workspace save failed')
        def query(statement, *params, check=True):
            p = execute('python', '-c', SQL, statement, *params, timeout=30, check=check)
            return json.loads(p.stdout) if p.returncode == 0 else None
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            row = query('select current_user,current_database(),host(inet_client_addr())', check=False)
            if row is not None:
                break
            time.sleep(1)
        else:
            raise RuntimeError('PostgreSQL did not accept loopback SQL')
        require(row == [['postgres', 'postgres', '127.0.0.1']], 'Unexpected SQL identity')
        query('create table devcontainer_proof (marker text primary key)')
        query('insert into devcontainer_proof values ($1)', marker)
        require(query('select marker from devcontainer_proof') == [[marker]], 'SQL readback failed')
        follower_proof['marker'] = marker
        require(all((checkout / p).read_bytes() == originals[p] for p in (COMPOSE, CONFIG)),
                'CLI changed the upstream configuration')

    def check_live_follower():
        db = compose('ps', '-q', 'db').stdout.decode().strip()
        original_app = app
        require(db and original_app and db != original_app, 'Missing original app or database')
        meminfo = docker('exec', original_app, 'cat', '/proc/meminfo').stdout.decode()
        total = re.search(r'^MemTotal:\s+(\d+) kB$', meminfo, flags=re.MULTILINE)
        require(total, 'Guest did not report its usable memory')
        def app_query(statement):
            result = docker('exec', '--user', 'vscode', '--workdir', '/workspaces/project', original_app,
                            'python', '-c', SQL, statement, timeout=30)
            return json.loads(result.stdout)
        statement = ('select marker, pg_postmaster_start_time()::text, current_user, current_database(), '
                     'host(inet_client_addr()) from devcontainer_proof')
        before = app_query(statement)
        require(len(before) == 1 and before[0][0] == follower_proof['marker'] and
                before[0][2:] == ['postgres', 'postgres', '127.0.0.1'], 'Seeded loopback SQL row missing')
        overlay = work / 'live-follower.json'
        overlay.write_text(json.dumps({'services': {'observer': {
            'image': 'python:3.12-alpine', 'network_mode': 'service:db',
            'command': ['python', '-c', 'import time; time.sleep(3600)']}}}))
        def follower_compose(*args, **kwargs):
            return docker('compose', '-p', project, '-f', checkout / COMPOSE, '-f', overlay, *args, **kwargs)
        observer = None
        try:
            follower_compose('up', '--no-deps', '--pull', 'never', '-d', 'observer', timeout=240)
            observer = follower_compose('ps', '-q', 'observer').stdout.decode().strip()
            require(observer and observer not in (original_app, db), 'Observer is not a new container')
            record, = json.loads(docker('inspect', observer).stdout)
            require(record['State']['Running'] and not record['Mounts'] and
                    record['HostConfig']['NetworkMode'] == 'container:' + db, 'Invalid observer configuration')
            def namespaces(container):
                result = docker('exec', container, 'sh', '-ec',
                                'cat /proc/sys/kernel/random/boot_id; readlink /proc/self/ns/pid; readlink /proc/self/ns/net')
                return result.stdout.decode().splitlines()
            app_ns, db_ns, observer_ns = (namespaces(container) for container in (original_app, db, observer))
            require(len(app_ns) == len(db_ns) == len(observer_ns) == 3 and
                    app_ns[0] == db_ns[0] == observer_ns[0] and
                    app_ns[2] == db_ns[2] == observer_ns[2] and
                    observer_ns[1] not in (app_ns[1], db_ns[1]), 'Observer namespace isolation mismatch')
            # Load the identical client source over stdin; the observer has no workspace mount.
            client = (checkout / 'stackdb.py').read_bytes()
            loader = ("import sys,types; m=types.ModuleType('stackdb'); sys.modules['stackdb']=m; "
                      "exec(compile(sys.stdin.buffer.read(), 'stackdb.py', 'exec'), m.__dict__); " + SQL)
            result = docker('exec', '-i', observer, 'python', '-c', loader, statement, input=client, timeout=30)
            require(json.loads(result.stdout) == before, 'Observer loopback SQL did not read the seeded row')
            require(compose('ps', '-q', 'app').stdout.decode().strip() == original_app and
                    compose('ps', '-q', 'db').stdout.decode().strip() == db and app_query(statement) == before,
                    'Original containers or PostgreSQL process changed')
        finally:
            follower_compose('rm', '-s', '-f', 'observer', timeout=240)
        require(observer and not follower_compose('ps', '-aq', 'observer').stdout.strip(),
                'Observer survived removal')
        require(compose('ps', '-q', 'app').stdout.decode().strip() == original_app and
                compose('ps', '-q', 'db').stdout.decode().strip() == db and app_query(statement) == before,
                'Original containers or PostgreSQL process changed after observer removal')
        follower_proof.update(observer=observer, app=original_app, db=db, boot_id=db_ns[0],
                              guest_memtotal_kib=int(total.group(1)), postmaster_start=before[0][1],
                              loopback_sql=True, removed=True)

    rebuild_proof = {}
    bind_source = work / 'fresh-rebuild-bind'
    def check_rebuild(phase, event):
        nonlocal app, built_image, cache_marker
        expected = ('before:' + event['run'] + '\n' if phase == 'before' else
                    'before:' + event['firstRun'] + '\nafter:' + event['challenge'] + '\n')
        require(event['file'] == '.dockair-rebuild-note.txt' and event['value'] == expected
                and event['saved'] and not event['dirty'] and not event['closed']
                and (checkout / event['file']).read_text() == expected, 'Editor rebuild document mismatch')
        ids = docker('ps', '-q', '--no-trunc', '--filter', 'label=devcontainer.local_folder=' + str(checkout),
                     '--filter', 'label=devcontainer.config_file=' + str(checkout / CONFIG)).stdout.decode().splitlines()
        require(len(ids) == 1, 'Expected one live workspace app')
        app = ids[0]
        record, = json.loads(docker('inspect', app).stdout)
        require(record['Config']['Labels'].get('com.docker.compose.project') == project
                and record['Config']['Labels'].get('com.docker.compose.service') == 'app', 'Wrong app identity')
        descriptor = image_descriptor()
        require(descriptor and record['Image'] == descriptor['digest'], 'Unexpected app image')
        built_image = descriptor
        db = compose('ps', '-q', 'db').stdout.decode().strip()
        require(db and db != app and record['HostConfig']['NetworkMode'] == 'container:' + db, 'Wrong database network')
        db_record, = json.loads(docker('inspect', db).stdout)
        require(db_record['State']['Running'], 'Database is not running')
        boot = docker('exec', db, 'cat', '/proc/sys/kernel/random/boot_id').stdout.decode().strip()
        def query(statement, *params):
            result = docker('exec', '--user', 'vscode', '--workdir', '/workspaces/project', app,
                            'python', '-c', SQL, statement, *params, timeout=30)
            return json.loads(result.stdout)
        marker = rebuild_proof.get('marker')
        if phase == 'before':
            deadline = time.monotonic() + 90
            while True:
                try:
                    query('select 1')
                    break
                except (RuntimeError, subprocess.TimeoutExpired):
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(1)
            marker = secrets.token_hex(16)
            query('create table editor_rebuild_proof (marker text primary key)')
            query('insert into editor_rebuild_proof values ($1)', marker)
            rebuild_proof['marker'] = marker
        rows = query('select marker, pg_postmaster_start_time()::text from editor_rebuild_proof')
        require(len(rows) == 1 and rows[0][0] == marker, 'Committed SQL row missing')
        current = {'app': app, 'image': record['Image'], 'db': db, 'boot_id': boot, 'postmaster_start': rows[0][1]}
        edit = ('\nENV DOCKAIR_REBUILD_PROOF=' + marker + '\n').encode()
        if phase == 'before':
            rebuild_proof['before'] = current
            path = checkout / DOCKERFILE
            path.write_bytes(path.read_bytes() + edit)
            if rebuild_bind:
                bind_source.mkdir(mode=0o755)
                bind_source.chmod(0o755)
                bind_marker = secrets.token_hex(16)
                marker_path = bind_source / 'host-marker'
                marker_path.write_text(bind_marker)
                marker_path.chmod(0o644)
                st = bind_source.stat()
                rebuild_proof['bind'] = {'source': str(bind_source), 'device': st.st_dev,
                                         'inode': st.st_ino, 'marker': bind_marker}
                add_rebuild_bind(checkout / COMPOSE, bind_source)
        else:
            previous = rebuild_proof['before']
            require((checkout / DOCKERFILE).read_bytes() == originals[DOCKERFILE].replace(token, b'3.15-trixie')
                    + edit, 'Rebuild source change was lost')
            require(current['app'] != previous['app'] and current['image'] != previous['image'],
                    'Rebuild did not replace the application container and its image')
            actual = docker('exec', '--user', 'vscode', app, 'printenv', 'DOCKAIR_REBUILD_PROOF').stdout.decode().strip()
            require(actual == marker, 'Rebuilt app did not execute with the new Dockerfile environment')
            require(all(current[k] == previous[k] for k in ('db', 'boot_id', 'postmaster_start')),
                    'Database container or PostgreSQL process changed during rebuild')
            receipt = json.loads((checkout / '.dockair-rebuild-user.json').read_bytes())
            require(receipt['user'] == 'vscode' and receipt['uid'] > 0, 'Rebuilt editor task is not non-root')
            if rebuild_bind:
                proof = rebuild_proof['bind']
                st = bind_source.stat()
                require(not bind_source.is_symlink() and (st.st_dev, st.st_ino) == (proof['device'], proof['inode']),
                        'Fresh bind source identity changed')
                mounts = [m for m in record['Mounts'] if m['Destination'] == '/dockair-rebuild-bind']
                require(len(mounts) == 1 and mounts[0]['Type'] == 'bind' and not mounts[0]['RW']
                        and Path(mounts[0]['Source']).resolve(strict=True) == bind_source.resolve(strict=True),
                        'Rebuilt app did not receive the fresh read-only bind')
                result = docker('exec', '--user', '1000', app, 'sh', '-ec',
                                'test "$(id -u)" = 1000; cat /dockair-rebuild-bind/host-marker')
                require(result.stdout.decode() == proof['marker'], 'UID 1000 could not read the fresh host marker')
                docker('exec', '--user', '0', app, 'python', '-c', """import errno, os, pathlib
assert os.getuid() == 0
try:
    pathlib.Path('/dockair-rebuild-bind/root-write').write_text('altered')
except OSError as error:
    assert error.errno == errno.EROFS, error
else:
    raise RuntimeError('fresh read-only directory accepted a root write')
""")
                require(not (bind_source / 'root-write').exists() and
                        (bind_source / 'host-marker').read_text() == proof['marker'],
                        'Fresh read-only bind allowed a root write')
                proof.update(uid1000_read=True, root_write_denied=True)
            rebuild_proof['after'] = current

    try:
        with serve(work, env, binary):
            require(not any(remaining()), 'Private gateway was not empty for this project')
            require(image_descriptor() is None, 'Choose a project whose application image tag is unused')
            owns_project = True
            if editor:
                from verify_pod_editor import verify_editor
                require('vscode' not in volume_names(), 'Private editor cache name is already in use')
                cache_was_absent = True
                # Open the local folder. The installed extension performs the first container operation.
                def editor_checkpoint():
                    check_workspace('vscode')
                    if live_follower:
                        check_live_follower()
                editor_proof = verify_editor(work, checkout, None, env, editor_checkpoint, reopen=True,
                                             rebuild=check_rebuild if rebuild else None)
                remote_user = editor_proof['remote_user']
            else:
                result = json.loads(dev('up', '--workspace-folder', checkout, '--user-data-folder',
                                        work / 'devcontainer-data', '--log-level', 'debug', timeout=900).stdout)
                require(result.get('outcome') == 'success', 'Dev Containers up did not succeed')
                remote_user = result.get('remoteUser')
                require(remote_user not in (None, '', 'root', '0'), 'Expected a non-root remote user')
                check_workspace(remote_user, result['containerId'])
            clean_project()
            clean = True
        print(json.dumps({'project': project, 'template_revision': REVISION,
                          'compose_sha256': hashlib.sha256(originals[COMPOSE]).hexdigest(),
                          'devcontainer_sha256': hashlib.sha256(originals[CONFIG]).hexdigest(),
                          'postgres_manifest': db_manifest, 'container': app,
                          'built_image_id': built_image['digest'], 'app_tag_absent_before_up': True,
                          'remote_user': remote_user, 'workspace_label_discovery': True,
                          'nonroot_edit': True, 'loopback_sql': True, 'compose_down_volumes': True,
                          **({'editor': editor_proof} if editor else {}),
                          **({'rebuild': rebuild_proof} if rebuild else {}),
                          **({'live_follower': follower_proof} if live_follower else {})}))
    finally:
        if owns_project and not clean:
            with serve(work, env, binary):
                clean_project()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dockair', type=Path, default=ROOT / 'bin/dockair')
    parser.add_argument('--template', type=Path, required=True, help='devcontainers/templates checkout at the verified revision')
    parser.add_argument('--project', default=None, help='explicit test-owned Compose project')
    parser.add_argument('--editor', action='store_true', help='reopen the local folder with the installed VS Code extension')
    parser.add_argument('--live-follower', action='store_true', help='add and remove a live database network follower (requires --editor)')
    parser.add_argument('--rebuild', action='store_true', help='rebuild through VS Code and verify uninterrupted PostgreSQL (requires --editor)')
    parser.add_argument('--rebuild-bind', action='store_true', help='add a fresh read-only bind for the editor rebuild (requires --editor --rebuild)')
    parser.add_argument('--cli', type=Path, default=CLI, help='Dev Containers CLI JavaScript entry point')
    args = parser.parse_args()
    if args.live_follower and not args.editor:
        parser.error('--live-follower requires --editor')
    if args.rebuild and not args.editor:
        parser.error('--rebuild requires --editor')
    if args.rebuild_bind and not (args.editor and args.rebuild):
        parser.error('--rebuild-bind requires --editor and --rebuild')
    binary, template = (p.resolve(strict=True) for p in (args.dockair, args.template))
    cli = None if args.editor else args.cli.resolve(strict=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', binary], check=True)
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(128 + signum))
    work = Path(tempfile.mkdtemp(prefix='da-devcold-', dir='/private/tmp'))
    try:
        verify(work, binary, template, cli, args.project or 'devcold-' + secrets.token_hex(5), args.editor, args.rebuild, args.live_follower, args.rebuild_bind)
    except BaseException:
        print('Private diagnostics retained in', work, file=sys.stderr)
        raise
    shutil.rmtree(work)
