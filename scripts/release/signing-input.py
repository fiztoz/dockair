#!/usr/bin/env python3
"""Transfer build outputs, never a working tree or dependency cache, to a fresh signing runner."""
import hashlib
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
POD = runpy.run_path(str(ROOT / 'runtime/pod/packaged_assets.py'))
POD_FILES = {'dockair-pod/' + name for name in (*POD['FILES'], POD['MANIFEST'])}
PROGRAMS = {'dockair', 'dockair-desktop'}
EXECUTABLES = PROGRAMS | {'dockair-pod/' + name for name in POD['EXECUTABLES']}
REQUIRED = POD_FILES | PROGRAMS | {'licenses/LICENSE', 'licenses/NOTICE'}


def checksum(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            result.update(chunk)
    return result.hexdigest()


def pack(path, identity):
    binary = ROOT / 'bin'
    POD['verify_bundle'](binary / 'dockair-pod')
    with tempfile.TemporaryDirectory() as temp:
        notices = Path(temp) / 'licenses'
        subprocess.run([sys.executable, '-IB', str(ROOT / 'scripts/release/collect-notices.py'),
                        str(notices), '--with-pod'], check=True)
        with zipfile.ZipFile(path, 'x', allowZip64=False) as archive:
            archive.comment = identity
            for name in sorted(POD_FILES | PROGRAMS):
                archive.write(binary / name, name)
            for entry in sorted(notices.rglob('*')):
                if entry.is_file():
                    archive.write(entry, entry.relative_to(temp))
    print(checksum(path))


def unpack(path, identity, expected):
    if not re.fullmatch('[0-9a-f]{64}', expected) or checksum(path) != expected:
        raise SystemExit('Signing input digest mismatch')
    with zipfile.ZipFile(path) as archive:
        if archive.comment != identity:
            raise SystemExit('Signing input revision or version mismatch')
        names = set()
        total = 0
        for entry in archive.infolist():
            name = entry.filename
            total += entry.file_size
            if (name in names or name != entry.orig_filename or total > 512 * 1024 * 1024
                    or entry.compress_type != zipfile.ZIP_STORED or entry.is_dir()
                    or name not in REQUIRED and not name.startswith('licenses/third-party/')
                    or any(not part or part in ('.', '..') or ':' in part or '\\' in part for part in name.split('/'))):
                raise SystemExit('Unexpected signing input entry')
            names.add(name)
        if not REQUIRED.issubset(names) or 'licenses/third-party/go-standard-library/LICENSE' not in names:
            raise SystemExit('Incomplete signing input')
        # Fresh directory, exclusive regular files only. Never restore archive links, modes or ownership.
        target = Path.cwd() / 'bin'
        target.mkdir(mode=0o700)
        for name in sorted(names):
            dest = target / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(name) as src, dest.open('xb') as out:
                shutil.copyfileobj(src, out)
            dest.chmod(0o755 if name in EXECUTABLES else 0o644)
    POD['verify_bundle'](target / 'dockair-pod')
    for name in POD_FILES - EXECUTABLES - {'dockair-pod/SHA256SUMS'}:
        if (target / name).read_bytes() != (ROOT / 'runtime/pod' / Path(name).name).read_bytes():
            raise SystemExit('Pod source differs from the release commit')
    for name in ('LICENSE', 'NOTICE'):
        if (target / 'licenses' / name).read_bytes() != (ROOT / name).read_bytes():
            raise SystemExit('Project notices differ from the release commit')


if __name__ == '__main__':
    os.umask(0o077)
    mode, file, commit, version, *extra = sys.argv[1:]
    if not re.fullmatch('[0-9a-f]{40}', commit) or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise SystemExit('Invalid signing input metadata')
    identity = (commit + ':' + version).encode('ascii')
    if mode == 'pack' and not extra:
        pack(Path(file), identity)
    elif mode == 'unpack' and len(extra) == 1:
        unpack(Path(file), identity, extra[0])
    else:
        raise SystemExit('Expected pack FILE COMMIT VERSION or unpack FILE COMMIT VERSION DIGEST')
