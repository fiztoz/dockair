import Foundation
import Testing

@testable import DockAirCore

@Test func containerDiffScriptMatchesMobyMetadataAndRecursivePathSemantics() async throws {
    let encoded = Data(containerDiffScript.utf8).base64EncodedString()
    let harness =
        "import base64\nns = {'__name__': 'diff_test'}\nexec(base64.b64decode('\(encoded)'), ns)\n" + #"""
            import os
            import pathlib
            import shutil
            import stat
            import tempfile
            E = ns['Entry']
            compare, different = ns['compare'], ns['different']
            def file(**values):
                row = dict(mode=stat.S_IFREG | 0o644, uid=0, gid=0, rdev=0, size=3,
                           mtime_ns=10000000001, capability=b'')
                row.update(values)
                return E(**row)
            directory = file(mode=stat.S_IFDIR | 0o755)
            def result(old, new):
                return {r['Path']: r['Kind'] for r in compare(old, new)}

            assert compare({}, {}) == []
            assert compare({'/same': file()}, {'/same': file()}) == []
            for field, value in [('mode', stat.S_IFREG | 0o600), ('uid', 12), ('gid', 34),
                                 ('rdev', 99), ('size', 4), ('mtime_ns', 20000000001),
                                 ('capability', b'cap')]:
                assert result({'/changed': file()}, {'/changed': file(**{field: value})}) == {'/changed': 0}, field
            assert not different(directory, directory._replace(size=999, mtime_ns=90000000000))
            assert not different(file(mtime_ns=10000000000), file(mtime_ns=10999999999))
            assert not different(file(mtime_ns=10999999999), file(mtime_ns=10000000000))
            assert different(file(mtime_ns=10000000001), file(mtime_ns=10000000002))
            assert different(file(mtime_ns=10000000000), file(mtime_ns=11000000000))
            assert result({}, {'/new': directory, '/new/child': file()}) == {'/new': 1, '/new/child': 1}
            assert result({'/gone': directory, '/gone/child': file()}, {}) == {'/gone': 2}
            assert result({'/parent': directory}, {'/parent': directory, '/parent/child': file()}) == {'/parent': 0, '/parent/child': 1}
            assert result({'/parent': directory, '/parent/child': file()}, {'/parent': directory}) == {'/parent': 0, '/parent/child': 2}
            assert result({'/replace': directory, '/replace/child': file()}, {'/replace': file()}) == {'/replace': 0}
            assert result({'/replace': file()}, {'/replace': directory, '/replace/child': file()}) == {'/replace': 0, '/replace/child': 1}
            special = {'/fifo': file(mode=stat.S_IFIFO | 0o600), '/socket': file(mode=stat.S_IFSOCK | 0o600),
                       '/char': file(mode=stat.S_IFCHR | 0o600, rdev=123), '/block': file(mode=stat.S_IFBLK | 0o600, rdev=456),
                       '/symlink': file(mode=stat.S_IFLNK | 0o777)}
            assert result({}, special) == {p: 1 for p in special}
            # Intentional delta: Moby 26's raw directory-mode bit also matches block/socket types.
            # We use exact POSIX typing, so these remain special files, including on replacement.
            for kind in (stat.S_IFBLK, stat.S_IFSOCK):
                assert different(file(mode=kind | 0o600), file(mode=kind | 0o600, size=4, mtime_ns=20000000001))
                assert result({'/replace': directory, '/replace/child': file()}, {'/replace': file(mode=kind | 0o600)}) == {'/replace': 0}
            unicode = {'/\u00e9': file(), '/e\u0301': file()}
            assert len(compare({}, unicode)) == 2, (list(unicode), compare({}, unicode))
            assert [r['Path'].encode() for r in compare({}, unicode)] == sorted(p.encode() for p in unicode)
            for bad in ['/', 'relative', '/a//b', '/a/../b', '/a/./b', '/a/', '/a\0b', '/\udcff', '/' + 'x' * 4096]:
                try:
                    ns['valid_path'](bad)
                    raise AssertionError('accepted invalid path ' + repr(bad))
                except ns['DiffUnsupported']:
                    pass
            assert ns['excluded']('/data/child', ['/data'])
            assert not ns['excluded']('/database', ['/data'])
            assert not ns['excluded']('/\u00e9', ['/e\u0301'])

            # Darwin has no Linux security.capability support. Only this I/O adapter is mocked;
            # the production traversal, lstat/no-follow logic and comparison run unchanged.
            ns['security_capability'] = lambda fd, name: b''
            with tempfile.TemporaryDirectory(prefix='dockair-diff-unit-') as work:
                base = pathlib.Path(work) / 'base'
                current = pathlib.Path(work) / 'current'
                outside = pathlib.Path(work) / 'outside'
                base.mkdir(); outside.mkdir()
                (outside / 'secret').write_text('must not traverse')
                (base / 'same').write_text('old')
                (base / 'deleted-dir').mkdir()
                (base / 'deleted-dir' / 'child').write_text('old')
                (base / 'mode').write_text('mode')
                (base / 'mode').chmod(0o644)
                shutil.copytree(base, current, symlinks=True)
                before_time = (current / 'same').stat()
                (current / 'same').write_text('NEW')
                os.utime(current / 'same', ns=(before_time.st_atime_ns, before_time.st_mtime_ns))
                (current / 'mode').chmod(0o600)
                shutil.rmtree(current / 'deleted-dir')
                (current / 'new').mkdir()
                (current / 'new' / 'line\nwith spaces').write_text('new')
                os.symlink('../outside', current / 'escape')
                os.mkfifo(current / 'fifo')
                os.link(current / 'same', current / 'hardlink')
                (current / 'mounted').mkdir()
                (current / 'mounted' / 'hidden').write_text('excluded')
                budget = [0]
                old = ns['scan'](str(base), ['/mounted'], budget)
                new = ns['scan'](str(current), ['/mounted'], budget)
                changes = result(old, new)
                assert changes == {'/deleted-dir': 2, '/escape': 1, '/fifo': 1, '/hardlink': 1,
                                   '/mode': 0, '/new': 1, '/new/line\nwith spaces': 1}, changes
                assert '/same' not in changes  # Like Moby, this is metadata diff, not a content hash.
                assert '/escape/secret' not in new and '/mounted/hidden' not in new
                ns['MAX_ENTRIES'] = 1
                try:
                    ns['scan'](str(base), [], [0])
                    raise AssertionError('entry limit ignored')
                except ns['DiffLimit']:
                    pass
                ns['MAX_ENTRIES'] = 100000
                ns['MAX_DEPTH'] = 0
                try:
                    ns['scan'](str(base), [], [0])
                    raise AssertionError('depth limit ignored')
                except ns['DiffLimit']:
                    pass
            print('metadata, recursive changes, no-follow traversal, exclusions and limits passed')
            """#
    let result = try await ProcessRunner(binary: "/usr/bin/python3").run(["-I", "-B", "-c", harness])
    #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
    #expect(String(decoding: result.stdout, as: UTF8.self).contains("limits passed"))
}
