package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"strings"

	"golang.org/x/sys/unix"
)

const (
	mirrorName = ".dockair-sync"
	maxFile    = 4 << 20
	maxFrame   = 8 << 20
	maxBytes   = 256 << 20
	maxEntries = 16384
	maxDepth   = 64
)

// The directory descriptor (kept across reconnects) proves ownership. A pathname,
// file inside the workload or Docker label alone does not grant deletion authority.
type mirror struct {
	dir   *os.File
	sizes map[string]int
	total int
}

func validPath(s string) bool {
	return fs.ValidPath(s) && s != "." && !strings.ContainsRune(s, 0) && len(s) <= 4096 && strings.Count(s, "/") < maxDepth
}

func (m *mirror) begin(root *os.File) error {
	fd := int(root.Fd())
	if m.dir == nil {
		if err := unix.Mkdirat(fd, mirrorName, 0755); err != nil {
			return fmt.Errorf("new mirror requires unused %s: %w", mirrorName, err)
		}
	}
	current, err := openChild(fd, mirrorName)
	if err != nil {
		return err
	}
	if m.dir == nil {
		m.dir = os.NewFile(uintptr(current), mirrorName)
	} else {
		defer unix.Close(current)
		var currentStat, heldStat unix.Stat_t
		if err := unix.Fstat(current, &currentStat); err != nil {
			return err
		}
		if err := unix.Fstat(int(m.dir.Fd()), &heldStat); err != nil {
			return err
		}
		if currentStat.Dev != heldStat.Dev || currentStat.Ino != heldStat.Ino {
			return errors.New("mirror identity changed")
		}
		remaining := maxEntries
		if err := clearDirectory(current, 0, &remaining); err != nil {
			return err
		}
	}
	m.sizes = make(map[string]int)
	m.total = 0
	return nil
}

// Each directory lookup stays on the original mount and refuses links. All
// modifying syscalls operate on a single basename relative to a pinned parent.
func (m *mirror) parent(s string) (int, string, error) {
	if !validPath(s) {
		return -1, "", errors.New("invalid relative path")
	}
	parts := strings.Split(s, "/")
	fd, err := unix.Dup(int(m.dir.Fd()))
	if err != nil {
		return -1, "", err
	}
	for _, component := range parts[:len(parts)-1] {
		next, err := openChild(fd, component)
		unix.Close(fd)
		if err != nil {
			return -1, "", err
		}
		fd = next
	}
	return fd, parts[len(parts)-1], nil
}

func entryType(fd int, name string) (uint32, error) {
	var info unix.Stat_t
	err := unix.Fstatat(fd, name, &info, unix.AT_SYMLINK_NOFOLLOW)
	return uint32(info.Mode) & unix.S_IFMT, err
}

func clearDirectory(fd, depth int, remaining *int) error {
	snapshot, err := openChild(fd, ".")
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(snapshot), "mirror-directory")
	defer f.Close()
	for {
		names, err := f.Readdirnames(64)
		for _, name := range names {
			*remaining--
			if *remaining < 0 {
				return errors.New("mirror entry limit exceeded")
			}
			if err := removeEntry(fd, name, depth+1, remaining); err != nil {
				return err
			}
		}
		if errors.Is(err, os.ErrNotExist) {
			return err
		}
		if len(names) == 0 && err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

func removeEntry(fd int, name string, depth int, remaining *int) error {
	if depth > maxDepth {
		return errors.New("mirror too deep")
	}
	kind, err := entryType(fd, name)
	if errors.Is(err, unix.ENOENT) {
		return nil
	}
	if err != nil {
		return err
	}
	if kind != unix.S_IFDIR {
		return unix.Unlinkat(fd, name, 0)
	}
	child, err := openChild(fd, name)
	if err != nil {
		return err
	}
	defer unix.Close(child)
	if err := clearDirectory(child, depth, remaining); err != nil {
		return err
	}
	return unix.Unlinkat(fd, name, unix.AT_REMOVEDIR)
}

func (m *mirror) forget(name string) {
	for key, size := range m.sizes {
		if key == name || strings.HasPrefix(key, name+"/") {
			m.total -= size
			delete(m.sizes, key)
		}
	}
}

func (m *mirror) apply(req request) error {
	fd, name, err := m.parent(req.Path)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	oldSize, known := m.sizes[req.Path]
	switch req.Op {
	case "mkdir", "put":
		if !known && len(m.sizes) >= maxEntries {
			return errors.New("mirror entry limit exceeded")
		}
		if req.Op == "mkdir" {
			err := unix.Mkdirat(fd, name, 0755)
			if errors.Is(err, unix.EEXIST) {
				child, openErr := openChild(fd, name)
				if openErr != nil {
					return openErr
				}
				unix.Close(child)
			} else if err != nil {
				return err
			}
			m.sizes[req.Path] = 0
			return nil
		}
		if len(req.Data) > maxFile || m.total-oldSize+len(req.Data) > maxBytes {
			return errors.New("mirror byte limit exceeded")
		}
		kind, err := entryType(fd, name)
		if err == nil && kind != unix.S_IFREG {
			return errors.New("put requires a regular file or unused name")
		}
		if err != nil && !errors.Is(err, unix.ENOENT) {
			return err
		}
		var nonce [16]byte
		rand.Read(nonce[:])
		tmp := ".dockair-" + hex.EncodeToString(nonce[:])
		out, err := unix.Openat(fd, tmp, unix.O_WRONLY|unix.O_EXCL|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0644)
		if err != nil {
			return err
		}
		defer unix.Unlinkat(fd, tmp, 0)
		f := os.NewFile(uintptr(out), tmp)
		_, err = f.Write(req.Data)
		closeErr := f.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
		if err := unix.Renameat(fd, tmp, fd, name); err != nil {
			return err
		}
		m.total += len(req.Data) - oldSize
		m.sizes[req.Path] = len(req.Data)
	case "remove":
		remaining := maxEntries
		if err := removeEntry(fd, name, strings.Count(req.Path, "/")+1, &remaining); err != nil {
			return err
		}
		m.forget(req.Path)
	case "rename":
		if !known {
			return errors.New("rename source is not in the host snapshot")
		}
		dest, to, err := m.parent(req.To)
		if err != nil {
			return err
		}
		defer unix.Close(dest)
		if req.To == req.Path {
			return nil
		}
		kind, err := entryType(fd, name)
		if err != nil {
			return err
		}
		if kind != unix.S_IFDIR && kind != unix.S_IFREG {
			return errors.New("rename requires normal mirror data")
		}
		if err := unix.Renameat(fd, name, dest, to); err != nil {
			return err
		}
		m.forget(req.To)
		moved := make(map[string]int)
		for key, size := range m.sizes {
			if key == req.Path || strings.HasPrefix(key, req.Path+"/") {
				relative := strings.TrimPrefix(key, req.Path)
				moved[path.Clean(req.To+relative)] = size
				delete(m.sizes, key)
			}
		}
		for key, size := range moved {
			m.sizes[key] = size
		}
	default:
		return errors.New("unsupported mirror operation")
	}
	return nil
}
