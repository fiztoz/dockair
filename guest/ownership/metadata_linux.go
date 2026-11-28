package main

import (
	"encoding/binary"
	"errors"
	"syscall"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"
)

// VZ exports user.* xattrs from APFS even at a directory share's synthetic
// root. Never key ownership by guest inode number: that number can differ
// between VMs viewing the same host file.
const privatePrefix = "user.dockair.bindfs.v1."
const permissionBits = uint32(01777) // No set-UID or set-GID executables on a host bind.

type metadataTarget struct {
	path string
	fd   int // -1 for a non-following path lookup
}

func (t metadataTarget) get(name string, b []byte) (int, error) {
	if t.fd >= 0 {
		return unix.Fgetxattr(t.fd, privatePrefix+name, b)
	}
	return unix.Lgetxattr(t.path, privatePrefix+name, b)
}

func (t metadataTarget) put(name string, b []byte) error {
	if t.fd >= 0 {
		return unix.Fsetxattr(t.fd, privatePrefix+name, b, 0)
	}
	return unix.Lsetxattr(t.path, privatePrefix+name, b, 0)
}

func (t metadataTarget) field(name string, fallback uint32) (uint32, error) {
	var b [4]byte
	count, err := t.get(name, b[:])
	if errors.Is(err, unix.ENODATA) {
		return fallback, nil
	}
	if err != nil {
		return 0, err
	}
	if count != len(b) {
		return 0, syscall.EIO
	}
	return binary.LittleEndian.Uint32(b[:]), nil
}

func (t metadataTarget) setField(name string, value uint32) syscall.Errno {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], value)
	return fs.ToErrno(t.put(name, b[:]))
}

func (t metadataTarget) initial(uid, gid, mode uint32) syscall.Errno {
	var b [12]byte
	binary.LittleEndian.PutUint32(b[0:], uid)
	binary.LittleEndian.PutUint32(b[4:], gid)
	binary.LittleEndian.PutUint32(b[8:], mode&permissionBits)
	return fs.ToErrno(t.put("created", b[:]))
}

func (t metadataTarget) apply(attr *fuse.Attr) syscall.Errno {
	uid, gid, mode := attr.Uid, attr.Gid, attr.Mode&permissionBits
	var b [12]byte
	count, err := t.get("created", b[:])
	switch {
	case err == nil && count == len(b):
		uid = binary.LittleEndian.Uint32(b[0:])
		gid = binary.LittleEndian.Uint32(b[4:])
		mode = binary.LittleEndian.Uint32(b[8:])
	case err == nil:
		return syscall.EIO
	case !errors.Is(err, unix.ENODATA):
		return fs.ToErrno(err)
	}
	if attr.Uid, attr.Gid, err = t.owners(uid, gid); err != nil {
		return fs.ToErrno(err)
	}
	if mode, err = t.field("mode", mode); err != nil {
		return fs.ToErrno(err)
	}
	attr.Mode = (attr.Mode & syscall.S_IFMT) | (mode & permissionBits)
	return 0
}
