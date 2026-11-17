/// Runs only in an isolated Linux helper. Neither target filesystem is executed or writable.
/// Moby 26-style metadata comparison, not content hashes, with exact POSIX directory typing.
let containerDiffScript = #"""
    import errno
    import json
    import os
    import stat
    import sys
    from collections import namedtuple

    MAX_ENTRIES = 100000
    MAX_DEPTH = 256
    MAX_PATH_BYTES = 4096
    MAX_OUTPUT_BYTES = 8 * 1024 * 1024
    Entry = namedtuple('Entry', 'mode uid gid rdev size mtime_ns capability')

    class DiffUnsupported(Exception):
        pass

    class DiffLimit(Exception):
        pass

    def valid_path(path):
        try:
            size = len(path.encode('utf-8', 'strict'))
        except UnicodeError:
            raise DiffUnsupported('non-UTF-8 filesystem names')
        if not path.startswith('/') or path == '/' or size > MAX_PATH_BYTES:
            raise DiffUnsupported('unsupported filesystem path')
        if any(p in ('', '.', '..') for p in path[1:].split('/')) or '\0' in path:
            raise DiffUnsupported('noncanonical filesystem path')

    def exclusions(values):
        for value in values:
            valid_path(value)
        return tuple(values)

    def excluded(path, values):
        return any(path == v or path.startswith(v + '/') for v in values)

    def security_capability(fd, name):
        # Linux lgetxattr through the held directory descriptor; never follow a target symlink.
        try:
            value = os.getxattr('/proc/self/fd/%d/%s' % (fd, name),
                                'security.capability', follow_symlinks=False)
        except OSError as error:
            if error.errno == errno.ENODATA:
                return b''
            raise
        if len(value) > 64:
            raise DiffUnsupported('invalid file capability metadata')
        return value

    def scan(root, ignored, budget):
        result = {}
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
        def walk(fd, parent, depth):
            if depth > MAX_DEPTH:
                raise DiffLimit('filesystem nesting exceeds 256 levels')
            with os.scandir(fd) as iterator:
                for child in iterator:
                    path = parent + '/' + child.name
                    valid_path(path)
                    if excluded(path, ignored):
                        continue
                    budget[0] += 1
                    if budget[0] > MAX_ENTRIES:
                        raise DiffLimit('filesystem comparison exceeds 100000 entries')
                    info = os.stat(child.name, dir_fd=fd, follow_symlinks=False)
                    result[path] = Entry(info.st_mode, info.st_uid, info.st_gid, info.st_rdev,
                                         info.st_size, info.st_mtime_ns, security_capability(fd, child.name))
                    if stat.S_ISDIR(info.st_mode):
                        directory = os.open(child.name, flags, dir_fd=fd)
                        try:
                            walk(directory, path, depth + 1)
                        finally:
                            os.close(directory)
        directory = os.open(root, flags)
        try:
            walk(directory, '', 0)
        finally:
            os.close(directory)
        return result

    def same_time(a, b):
        # Moby tolerates whole-second tar timestamp precision on either side.
        return a // 1000000000 == b // 1000000000 and (
            a % 1000000000 == b % 1000000000 or a % 1000000000 == 0 or b % 1000000000 == 0)

    def different(a, b):
        if (a.mode, a.uid, a.gid, a.rdev, a.capability) != (b.mode, b.uid, b.gid, b.rdev, b.capability):
            return True
        # Directory size/mtime, inode numbers, atime, ctime and link counts are not change tests.
        # Exact POSIX types deliberately avoid Moby 26's raw S_IFDIR bit quirk for block/socket modes.
        return not stat.S_ISDIR(a.mode) and (a.size != b.size or not same_time(a.mtime_ns, b.mtime_ns))

    def compare(old, current):
        def children(tree):
            result = {}
            for path in tree:
                parent = path.rpartition('/')[0] or '/'
                result.setdefault(parent, set()).add(path)
            return result
        old_children, new_children = children(old), children(current)
        changes = {}
        def visit(path):
            before, after = old.get(path), current.get(path)
            if after is None:
                changes[path] = 2
                return True  # A deleted directory is recursive; do not enumerate its old children.
            if before is None:
                changes[path] = 1
            elif different(before, after):
                changes[path] = 0
            descendant_changed = False
            if stat.S_ISDIR(after.mode):
                previous = old_children.get(path, set()) if before and stat.S_ISDIR(before.mode) else set()
                for child in previous | new_children.get(path, set()):
                    descendant_changed = visit(child) or descendant_changed
                if descendant_changed and path not in changes:
                    changes[path] = 0
            return path in changes or descendant_changed
        for path in old_children.get('/', set()) | new_children.get('/', set()):
            visit(path)
        # Go/Moby path order is bytewise, not locale or Unicode-normalization order.
        return [{'Path': path, 'Kind': changes[path]}
                for path in sorted(changes, key=lambda p: p.encode('utf-8'))]

    def main(arguments):
        if len(arguments) != 3:
            raise DiffUnsupported('invalid inspector arguments')
        ignored = exclusions(json.loads(arguments[2]))
        budget = [0]
        old = scan(arguments[0], ignored, budget)
        current = scan(arguments[1], ignored, budget)
        output = json.dumps(compare(old, current), ensure_ascii=True, separators=(',', ':')).encode('ascii')
        if len(output) > MAX_OUTPUT_BYTES:
            raise DiffLimit('filesystem changes exceed 8 MiB')
        sys.stdout.buffer.write(output)

    if __name__ == '__main__':
        try:
            main(sys.argv[1:])
        except DiffUnsupported as error:
            print('diff unsupported: ' + str(error), file=sys.stderr)
            sys.exit(61)
        except DiffLimit as error:
            print('diff limit: ' + str(error), file=sys.stderr)
            sys.exit(60)
        except Exception as error:
            print('diff inspection failed: ' + str(error), file=sys.stderr)
            sys.exit(62)
    """#
