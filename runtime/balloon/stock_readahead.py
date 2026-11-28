#!/usr/bin/env python3
"""Compare the installed Apple runtime with three init images on fresh, serial VMs."""
import argparse
import hashlib
import itertools
import json
import plistlib
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from urllib.parse import unquote, urlparse

from benchmark import APPLE, attributed_worker, confirm_worker_exit, usage, virtual_machines

# arm64 manifest in the Apple vminit 0.54.0 index pinned by guest/build-image.py.
# Apple stores this system image outside the user-facing image inspection list.
STOCK_ARM64_MANIFEST = '9a96afedb91d48be2b089c97664045acd8832fbe6ccac336876fa93ff58cd7fe'


def command(*args):
    result = subprocess.run(args, text=True, capture_output=True, timeout=90)
    if result.returncode:
        raise RuntimeError(f'{shlex.join(args)} exited {result.returncode}: {result.stderr.strip()}')
    return result.stdout


def read_json(path):
    return json.loads(path.read_text())


def cached_arm64_manifest(cli, ref):
    image, = json.loads(command(cli, 'image', 'inspect', ref))
    digest, = [v['digest'] for v in image['variants'] if v['platform'].get('architecture') == 'arm64'
               and v['platform'].get('os') == 'linux']
    return digest.removeprefix('sha256:')


def watch_ready(log, marker, stop, observed):
    while not stop.is_set():
        try:
            if marker in log.read_bytes().splitlines():
                observed.append(time.monotonic_ns())
                return
        except FileNotFoundError:
            pass
        stop.wait(0.002)


def checked_queues(cli, name, boot_log, arm):
    root, = re.findall(r'VFS: Mounted root \(ext4 filesystem\).*?on device (\d+:\d+)\.', boot_log)
    marks = re.findall(r'dockair init-disk (\d+:\d+) read-ahead (\d+) -> 16 KiB verified', boot_log)
    probe = '''
        set -eu
        workload=$(awk '$5 == "/" { print $3; exit }' /proc/self/mountinfo)
        for device in "$1" "$workload"; do
            cat "/sys/dev/block/$device/dev" "/sys/dev/block/$device/queue/read_ahead_kb"
        done
    '''
    init_dev, init_kib, data_dev, data_kib = command(
        cli, 'exec', name, '/bin/sh', '-c', probe, 'probe', root,
    ).splitlines()
    expected = '16' if arm == 'candidate' else '8192'
    if (root != init_dev or init_dev == data_dev or init_kib != expected
            or data_kib != '8192' or marks != ([(root, '8192')] if arm == 'candidate' else [])):
        raise ValueError(f'Unexpected root or workload queue: {root}, {init_kib}, {data_dev}, {data_kib}, {marks}')
    return dict(initDevice=root, initKiB=int(init_kib), workloadDevice=data_dev,
                workloadKiB=int(data_kib), bootMarkers=marks)


def measure(cli, workload, arm, ref, block, output):
    name = 'dockair-ra-' + uuid.uuid4().hex[:16]
    path = APPLE / 'containers' / name
    private_disk = path / 'initfs.ext4'
    before = virtual_machines()
    if path.exists():
        raise FileExistsError(path)
    marker = ('READY-' + name).encode()
    options = ['--init-image', ref] if ref else []
    stop = threading.Event()
    ready = []
    watcher = threading.Thread(target=watch_ready, args=(path / 'stdio.log', marker, stop, ready), daemon=True)
    identity = None
    try:
        watcher.start()
        begin = time.monotonic_ns()
        command(cli, 'create', '--name', name, '--label', 'dockair.read-ahead=' + name,
                '--network', 'none', '--cpus', '1', '--memory', '256M', *options, workload,
                '/bin/sh', '-c', 'echo "$1"; exec sleep 180', 'ready', marker.decode())
        start = time.monotonic_ns()
        command(cli, 'start', name)
        returned = time.monotonic_ns()
        watcher.join(15)
        if not ready:
            raise RuntimeError(f'No first workload action in {path}/stdio.log')
        first, = ready
        if first < start:
            raise RuntimeError('Workload readiness preceded container start')
        identity = attributed_worker(before, private_disk)
        pid, started = identity
        samples = []
        for second in range(1, (1 if block == 0 else 10) + 1):
            target = first + second * 1_000_000_000
            time.sleep(max(0, (target - time.monotonic_ns()) / 1e9))
            reading = usage(pid)
            if reading.started != started:
                raise ValueError('VZ worker identity changed')
            samples.append(dict(elapsedMs=(time.monotonic_ns()-first)/1e6, bytes=reading.footprint))
        if identity != attributed_worker(before, private_disk):
            raise ValueError('Private disk holder changed')
        queues = checked_queues(cli, name, (path / 'vminitd.log').read_text(errors='replace'), arm)
        config = read_json(path / 'runtime-configuration.json')
        workload_config = read_json(path / 'config.json')
        program = plistlib.loads((path / 'service.plist').read_bytes())['ProgramArguments'][0]
        kernel = Path(unquote(urlparse(config['kernel']['path']).path))
        kernel_digest = hashlib.sha256(kernel.read_bytes()).hexdigest()
        installed_runtime = (Path(cli).resolve().parents[1] /
                             'libexec/container/plugins/container-runtime-linux/bin/container-runtime-linux')
        if (workload_config['runtimeHandler'] != 'container-runtime-linux'
                or Path(program).resolve() != installed_runtime.resolve()
                or kernel.resolve() != (APPLE / 'kernels/default.kernel-arm64').resolve()
                or hashlib.sha256((path / 'kernel.bin').read_bytes()).hexdigest() != kernel_digest):
            raise ValueError(f'Unexpected stock runtime or kernel: {program}, {kernel}')
        result = dict(block=block, arm=arm, ref=ref, name=name, pid=pid, workerStarted=started,
                      privateDisk=str(private_disk), queues=queues, runtime=program, kernel=str(kernel),
                      kernelSHA256=kernel_digest,
                      initSnapshot=config['initialFilesystem']['source'], dataSnapshot=config['containerRootFilesystem']['source'],
                      workload=workload_config['image'], createMs=(start-begin)/1e6,
                      startReturnMs=(returned-start)/1e6, startReadyMs=(first-start)/1e6,
                      createReadyMs=(first-begin)/1e6, samples=samples,
                      footprintMiB=statistics.median([s['bytes'] for s in samples])/(1<<20))
    finally:
        stop.set()
        watcher.join(1)
        cfg = path / 'runtime-configuration.json'
        if cfg.exists():
            owner = read_json(cfg)['containerConfiguration']
            if owner['labels'].get('dockair.read-ahead') != name or owner['id'] != name:
                raise RuntimeError(f'Unexpected owner of {path}')
            command(cli, 'rm', '--force', name)
        confirm_worker_exit(identity, before, private_disk)
    with output.open('a') as log:
        print(json.dumps(result, separators=(',', ':')), file=log)
    print(f"{block} {arm:10s} {result['footprintMiB']:.2f} MiB, "
          f"{result['startReadyMs']:.1f} ms start-to-ready, {result['createReadyMs']:.1f} ms create-to-ready", flush=True)


def summarize(output):
    rows = [json.loads(line) for line in (output / 'runs.jsonl').read_text().splitlines()]
    names = ('stock', 'control', 'candidate')
    groups = [{r['arm']: r for r in rows if r['block'] == i} for i in range(1, 7)]
    if (len(rows) != 21 or len({(r['pid'], r['workerStarted']) for r in rows}) != 21
            or [tuple(group) for group in groups] != list(itertools.permutations(names))
            or any(len(r['samples']) != 10 for group in groups for r in group.values())):
        raise ValueError('Missing, duplicate, or out-of-order measurements')
    snapshots = {arm: {r['initSnapshot'] for r in rows if r['arm'] == arm} for arm in names}
    if (any(len(paths) != 1 for paths in snapshots.values())
            or len(set.union(*snapshots.values())) != 3 or len({r['dataSnapshot'] for r in rows}) != 1
            or len({r['kernelSHA256'] for r in rows}) != 1):
        raise ValueError('Unexpected change in images during study')
    expected = read_json(output / 'manifests.json')
    for row in rows:
        if (Path(row['initSnapshot']).parent.name != expected[row['arm']]
                or Path(row['dataSnapshot']).parent.name != expected['workload']):
            raise ValueError('Mounted snapshot does not match the cached arm64 manifest')
    metrics = ('footprintMiB', 'createMs', 'startReturnMs', 'startReadyMs', 'createReadyMs')

    def describe(values):
        return dict(median=statistics.median(values), min=min(values), max=max(values))

    by_arm = {arm: {key: describe([group[arm][key] for group in groups]) for key in metrics}
              for arm in names}
    paired = {}
    for baseline in ('stock', 'control'):
        paired[baseline] = {}
        for key in metrics:
            values = [group['candidate'][key] - group[baseline][key] for group in groups]
            percent = [delta / group[baseline][key] * 100 for delta, group in zip(values, groups)]
            paired[baseline][key] = dict(**describe(values), deltas=values, medianPercent=statistics.median(percent))
    report = dict(byArm=by_arm, candidateMinus=paired, blocks=[
        {arm: {key: row[key] for key in metrics} for arm, row in group.items()} for group in groups])
    (output / 'summary.json').write_text(json.dumps(report, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--control', required=True, help='already imported regular DockAir init reference')
    parser.add_argument('--candidate', required=True, help='already imported 16 KiB DockAir init reference')
    parser.add_argument('--workload', default='docker.io/library/alpine:3.22')
    parser.add_argument('--output', required=True, type=Path, help='new output directory')
    args = parser.parse_args()
    cli = shutil.which('container')
    if not cli:
        parser.error('Apple Container CLI must be on PATH')
    args.output.mkdir(parents=True, exist_ok=False)
    (args.output / 'invocation.txt').write_text(shlex.join(['python3', *sys.argv]) + '\n')
    refs = dict(stock=None, control=args.control, candidate=args.candidate)
    manifest_refs = dict(control=args.control, candidate=args.candidate, workload=args.workload)
    manifests = {arm: cached_arm64_manifest(cli, ref) for arm, ref in manifest_refs.items()}
    manifests['stock'] = STOCK_ARM64_MANIFEST
    (args.output / 'manifests.json').write_text(json.dumps(manifests, indent=2) + '\n')
    orders = [tuple(refs)] + list(itertools.permutations(refs))
    for block, order in enumerate(orders):
        for arm in order:
            measure(cli, args.workload, arm, refs[arm], block, args.output / 'runs.jsonl')
    summarize(args.output)


if __name__ == '__main__':
    main()
