package main

import (
	"bytes"
	"context"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"
)

type node struct{ fs.LoopbackNode }

// The process root is the authorized export. Preserve an opened file's
// identity across unlink and rename by using its backing fd for metadata.
func (n *node) target(f fs.FileHandle) metadataTarget {
	if h, ok := f.(*file); ok {
		return metadataTarget{fd: h.fd}
	}
	return metadataTarget{path: filepath.Join("/", n.Path(n.Root())), fd: -1}
}

func (n *node) child(name string) metadataTarget {
	return metadataTarget{path: filepath.Join(n.target(nil).path, name), fd: -1}
}

func (n *node) Lookup(ctx context.Context, name string, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	ch, errno := n.LoopbackNode.Lookup(ctx, name, out)
	if errno == 0 {
		errno = n.child(name).apply(&out.Attr)
	}
	return ch, errno
}

func (n *node) Getattr(ctx context.Context, f fs.FileHandle, out *fuse.AttrOut) syscall.Errno {
	if errno := n.LoopbackNode.Getattr(ctx, f, out); errno != 0 {
		return errno
	}
	return n.target(f).apply(&out.Attr)
}

func (n *node) Statx(context.Context, fs.FileHandle, uint32, uint32, *fuse.StatxOut) syscall.Errno {
	// Use the kernel's GETATTR fallback for statx as well as traditional stat.
	return syscall.ENOSYS
}

func (n *node) Setattr(ctx context.Context, f fs.FileHandle, in *fuse.SetAttrIn, out *fuse.AttrOut) syscall.Errno {
	t := n.target(f)
	if mode, ok := in.GetMode(); ok {
		if mode&06000 != 0 {
			return syscall.EPERM
		}
		if errno := t.setField("mode", mode&permissionBits); errno != 0 {
			return errno
		}
	}
	uid, setUID := in.GetUID()
	gid, setGID := in.GetGID()
	if err := t.setOwners(uid, setUID, gid, setGID); err != nil {
		return fs.ToErrno(err)
	}
	other := *in
	other.Valid &^= fuse.FATTR_MODE | fuse.FATTR_UID | fuse.FATTR_GID
	if errno := n.LoopbackNode.Setattr(ctx, f, &other, out); errno != 0 {
		return errno
	}
	return t.apply(&out.Attr)
}

type file struct {
	*fs.LoopbackFile
	fd int
}

// Avoid sending a raw backing fd or an arbitrary ioctl to a caller of this view.
func (*file) PassthroughFd() (int, bool) { return -1, false }
func (*file) Ioctl(context.Context, uint32, uint64, []byte, []byte) (int32, syscall.Errno) {
	return 0, syscall.ENOTTY
}

func wrap(f fs.FileHandle) *file {
	under := f.(*fs.LoopbackFile)
	fd, _ := under.PassthroughFd()
	return &file{LoopbackFile: under, fd: fd}
}

func (n *node) Open(ctx context.Context, flags uint32) (fs.FileHandle, uint32, syscall.Errno) {
	f, opts, errno := n.LoopbackNode.Open(ctx, flags)
	if errno != 0 {
		return nil, 0, errno
	}
	return wrap(f), opts, 0
}

func creator(ctx context.Context) (uid, gid uint32) {
	if caller, ok := fuse.FromContext(ctx); ok {
		return caller.Uid, caller.Gid
	}
	return 0, 0
}

func cleanupNew(path string, ino uint64, directory bool) {
	var st unix.Stat_t
	if unix.Lstat(path, &st) == nil && st.Ino == ino {
		if directory {
			_ = unix.Rmdir(path)
		} else {
			_ = unix.Unlink(path)
		}
	}
}

func (n *node) Create(ctx context.Context, name string, flags, mode uint32, out *fuse.EntryOut) (*fs.Inode, fs.FileHandle, uint32, syscall.Errno) {
	// Never chown the backing file. Bare host files created through this view
	// are private to the host owner. Linux access uses the FUSE mode and owner.
	ch, backing, opts, errno := n.LoopbackNode.Create(context.Background(), name, flags|unix.O_EXCL, 0600, out)
	if errno != 0 {
		return nil, nil, 0, errno
	}
	f := wrap(backing)
	uid, gid := creator(ctx)
	if errno := (metadataTarget{fd: f.fd}).initial(uid, gid, mode); errno != 0 {
		_ = f.Release(ctx)
		cleanupNew(n.child(name).path, out.Ino, false)
		return nil, nil, 0, errno
	}
	out.Uid, out.Gid, out.Mode = uid, gid, unix.S_IFREG|(mode&permissionBits)
	return ch, f, opts, 0
}

func (n *node) Mkdir(ctx context.Context, name string, mode uint32, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	ch, errno := n.LoopbackNode.Mkdir(context.Background(), name, 0700, out)
	if errno != 0 {
		return nil, errno
	}
	t := n.child(name)
	uid, gid := creator(ctx)
	if errno := t.initial(uid, gid, mode); errno != 0 {
		cleanupNew(t.path, out.Ino, true)
		return nil, errno
	}
	out.Uid, out.Gid, out.Mode = uid, gid, unix.S_IFDIR|(mode&permissionBits)
	return ch, 0
}

func (n *node) Link(ctx context.Context, target fs.InodeEmbedder, name string, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	ch, errno := n.LoopbackNode.Link(ctx, target, name, out)
	if errno == 0 {
		errno = n.child(name).apply(&out.Attr)
		if errno != 0 {
			cleanupNew(n.child(name).path, out.Ino, false)
		}
	}
	return ch, errno
}

func (n *node) Symlink(ctx context.Context, target, name string, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	ch, errno := n.LoopbackNode.Symlink(context.Background(), target, name, out)
	if errno != 0 {
		return nil, errno
	}
	uid, gid := creator(ctx)
	if uid != out.Uid || gid != out.Gid {
		t := n.child(name)
		if errno := t.initial(uid, gid, 0777); errno != 0 {
			cleanupNew(t.path, out.Ino, false)
			return nil, errno
		}
		out.Uid, out.Gid = uid, gid
	}
	return ch, 0
}

func (*node) Mknod(context.Context, string, uint32, uint32, *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	return nil, syscall.EOPNOTSUPP
}

func (*node) Tmpfile(context.Context, uint32, uint32, *fuse.EntryOut) (*fs.Inode, fs.FileHandle, uint32, syscall.Errno) {
	return nil, nil, 0, syscall.EOPNOTSUPP
}

func publicAttr(name string) bool {
	return strings.HasPrefix(name, "user.") && !strings.HasPrefix(name, privatePrefix)
}

func (n *node) Getxattr(ctx context.Context, key string, dest []byte) (uint32, syscall.Errno) {
	if !publicAttr(key) {
		return 0, syscall.ENODATA
	}
	return n.LoopbackNode.Getxattr(ctx, key, dest)
}

func (n *node) Setxattr(ctx context.Context, key string, data []byte, flags uint32) syscall.Errno {
	if !publicAttr(key) {
		return syscall.EPERM
	}
	return n.LoopbackNode.Setxattr(ctx, key, data, flags)
}

func (n *node) Removexattr(ctx context.Context, key string) syscall.Errno {
	if !publicAttr(key) {
		return syscall.EPERM
	}
	return n.LoopbackNode.Removexattr(ctx, key)
}

func (n *node) Listxattr(ctx context.Context, dest []byte) (uint32, syscall.Errno) {
	buf := make([]byte, 64<<10) // Linux XATTR_LIST_MAX
	size, err := unix.Llistxattr(n.target(nil).path, buf)
	if err != nil {
		return 0, fs.ToErrno(err)
	}
	var total int
	for _, key := range bytes.Split(buf[:size], []byte{0}) {
		if !publicAttr(string(key)) {
			continue
		}
		next := total + len(key) + 1
		if len(dest) > 0 {
			if next > len(dest) {
				return 0, syscall.ERANGE
			}
			copy(dest[total:], key)
			dest[next-1] = 0
		}
		total = next
	}
	return uint32(total), 0
}
