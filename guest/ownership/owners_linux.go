package main

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// Publishing a pair is one atomic xattr replacement. A change to only one
// field belongs to the generation it observed and never overwrites its peer.
// APFS carries these records between VMs; guest advisory locks are local.
type ownerGeneration [16]byte

func freshGeneration() ownerGeneration {
	var id ownerGeneration
	for id == (ownerGeneration{}) {
		rand.Read(id[:])
	}
	return id
}

func (id ownerGeneration) key(field string) string {
	return field + "." + hex.EncodeToString(id[:])
}

func (t metadataTarget) ownerBase() (base [24]byte, err error) {
	n, err := t.get("owner", base[:])
	if errors.Is(err, unix.ENODATA) {
		return base, nil // The zero generation uses creation or native ownership.
	}
	if err == nil && (n != len(base) || ownerGeneration(base[:16]) == (ownerGeneration{})) {
		err = unix.EIO
	}
	return base, err
}

// Every partial update gets its own identity, even when it writes the same
// numeric UID. This lets a reader detect a change and change-back without
// taking a cross-VM lock. An absent override is twenty zero bytes.
func (t metadataTarget) ownerOverride(key string) (b [20]byte, err error) {
	n, err := t.get(key, b[:])
	if errors.Is(err, unix.ENODATA) {
		return b, nil
	}
	if err == nil && (n != len(b) || ownerGeneration(b[:16]) == (ownerGeneration{})) {
		err = unix.EIO
	}
	return b, err
}

func (t metadataTarget) owners(uid, gid uint32) (uint32, uint32, error) {
	for {
		first, err := t.ownerBase()
		if err != nil {
			return 0, 0, err
		}
		gen := ownerGeneration(first[:16])
		u, g := uid, gid
		if gen == (ownerGeneration{}) {
			// Older opt-in builds wrote independent four-byte fields.
			if u, err = t.field("uid", uid); err != nil {
				return 0, 0, err
			}
			if g, err = t.field("gid", gid); err != nil {
				return 0, 0, err
			}
		} else {
			u, g = binary.LittleEndian.Uint32(first[16:]), binary.LittleEndian.Uint32(first[20:])
		}
		uidKey := gen.key("uid")
		before, err := t.ownerOverride(uidKey)
		if err != nil {
			return 0, 0, err
		}
		group, err := t.ownerOverride(gen.key("gid"))
		if err != nil {
			return 0, 0, err
		}
		after, err := t.ownerOverride(uidKey)
		if err != nil {
			return 0, 0, err
		}
		last, err := t.ownerBase()
		if err != nil {
			return 0, 0, err
		}
		// The UID stayed unchanged across the group read, and both were
		// read from the same generation. This is one coherent ownership pair.
		if first != last || before != after {
			continue
		}
		if before != ([20]byte{}) {
			u = binary.LittleEndian.Uint32(before[16:])
		}
		if group != ([20]byte{}) {
			g = binary.LittleEndian.Uint32(group[16:])
		}
		return u, g, nil
	}
}

func (t metadataTarget) removeOwnerKey(key string) {
	if t.fd >= 0 {
		_ = unix.Fremovexattr(t.fd, privatePrefix+key)
	} else {
		_ = unix.Lremovexattr(t.path, privatePrefix+key)
	}
}

func (t metadataTarget) retireOwnerOverrides() {
	// List *before* reading the current generation. Every listed override
	// belongs to a generation already published. Unique generations are never
	// reused, so removing a retired key cannot race a future valid update.
	buf := make([]byte, 64<<10)
	var n int
	var err error
	if t.fd >= 0 {
		n, err = unix.Flistxattr(t.fd, buf)
	} else {
		n, err = unix.Llistxattr(t.path, buf)
	}
	if err != nil {
		return
	}
	base, err := t.ownerBase()
	if err != nil {
		return
	}
	gen := ownerGeneration(base[:16])
	for _, name := range bytes.Split(buf[:n], []byte{0}) {
		key, internal := strings.CutPrefix(string(name), privatePrefix)
		field, version, _ := strings.Cut(key, ".")
		if internal && (field == "uid" || field == "gid") && len(version) == 32 && key != gen.key(field) {
			t.removeOwnerKey(key)
		}
	}
}

func (t metadataTarget) setOwners(uid uint32, setUID bool, gid uint32, setGID bool) error {
	if !setUID && !setGID {
		return nil
	}
	// Anchor the multiple xattr operations to the same backing inode across
	// a concurrent Mac rename. Linux user.* xattrs cannot be set on symlinks.
	if t.fd < 0 {
		fd, err := unix.Open(t.path, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err == syscall.ELOOP {
			return unix.EOPNOTSUPP
		}
		if err != nil {
			return err
		}
		defer unix.Close(fd)
		t = metadataTarget{fd: fd}
	}
	id := freshGeneration()
	if setUID && setGID {
		var base [24]byte
		copy(base[:16], id[:])
		binary.LittleEndian.PutUint32(base[16:], uid)
		binary.LittleEndian.PutUint32(base[20:], gid)
		if err := t.put("owner", base[:]); err != nil {
			return err
		}
		t.retireOwnerOverrides()
		return nil
	}
	base, err := t.ownerBase()
	if err != nil {
		return err
	}
	gen := ownerGeneration(base[:16])
	key, value := gen.key("gid"), gid
	if setUID {
		key, value = gen.key("uid"), uid
	}
	var b [20]byte
	copy(b[:16], id[:])
	binary.LittleEndian.PutUint32(b[16:], value)
	if err := t.put(key, b[:]); err != nil {
		return err
	}
	if current, err := t.ownerBase(); err == nil && current != base {
		// The full chown won this race. Retire our stale key without replaying
		// the earlier partial chown on the new owner.
		t.removeOwnerKey(key)
	}
	return nil
}
