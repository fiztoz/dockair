package main

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"testing"

	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"
)

func TestMetadataStaysWithTheFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "input")
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	opened := metadataTarget{fd: int(f.Fd())}
	byName := metadataTarget{path: path, fd: -1}
	if e := opened.initial(99, 88, 0640); e != 0 {
		t.Fatal(e)
	}
	if e := byName.setOwners(0, false, 100, true); e != nil {
		t.Fatal(e)
	}
	if e := opened.setField("mode", 0400); e != 0 {
		t.Fatal(e)
	}
	newName := filepath.Join(dir, "renamed")
	if err := os.Rename(path, newName); err != nil {
		t.Fatal(err)
	}
	check := func(target metadataTarget) {
		t.Helper()
		attr := fuse.Attr{Mode: syscall.S_IFREG | 0600}
		if e := target.apply(&attr); e != 0 {
			t.Fatal(e)
		}
		if attr.Uid != 99 || attr.Gid != 100 || attr.Mode != syscall.S_IFREG|0400 {
			t.Fatalf("wrong metadata: %+v", attr)
		}
	}
	check(metadataTarget{path: newName, fd: -1})
	if err := os.Remove(newName); err != nil {
		t.Fatal(err)
	}
	check(opened)
}

func TestFullChownPublishesOnePair(t *testing.T) {
	f, err := os.CreateTemp(t.TempDir(), "pair")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	inode := metadataTarget{fd: int(f.Fd())}
	check := func() error {
		uid, gid, err := inode.owners(0, 0)
		if err == nil && (uid < 1000 || gid != uid+17) {
			return fmt.Errorf("torn chown read: %d:%d", uid, gid)
		}
		return err
	}
	if err := inode.setOwners(1000, true, 1017, true); err != nil {
		t.Fatal(err)
	}
	var workers sync.WaitGroup
	start := make(chan struct{})
	for w := range 4 {
		workers.Go(func() {
			<-start
			for i := range 100 {
				if w < 2 {
					uid := uint32(1000 + w*100 + i)
					if err := inode.setOwners(uid, true, uid+17, true); err != nil {
						t.Error(err)
						return
					}
				}
				if err := check(); err != nil {
					t.Error(err)
					return
				}
			}
		})
	}
	close(start)
	workers.Wait()
}

func TestPartialChownsAndRetiredGenerations(t *testing.T) {
	f, err := os.CreateTemp(t.TempDir(), "partial")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	inode := metadataTarget{fd: int(f.Fd())}
	check := func(wantUID, wantGID uint32) {
		t.Helper()
		uid, gid, err := inode.owners(41, 42)
		if err != nil || uid != wantUID || gid != wantGID {
			t.Fatalf("owners = %d:%d, %v", uid, gid, err)
		}
	}
	// Existing files can carry old four-byte metadata or no metadata at all.
	check(41, 42)
	if e := inode.setField("uid", 43); e != 0 {
		t.Fatal(e)
	}
	check(43, 42)
	var workers sync.WaitGroup
	start := make(chan struct{})
	for _, uidOnly := range []bool{true, false} {
		workers.Go(func() {
			<-start
			for i := uint32(1); i <= 100; i++ {
				if err := inode.setOwners(2000+i, uidOnly, 3000+i, !uidOnly); err != nil {
					t.Error(err)
					return
				}
			}
		})
	}
	close(start)
	workers.Wait()
	check(2100, 3100)
	if err := inode.setOwners(500, true, 600, true); err != nil {
		t.Fatal(err)
	}
	check(500, 600)
	// A guest that started a UID-only update before this full chown can
	// finish its old-generation write late. The current pair cannot change.
	var late [20]byte
	late[0] = 1
	binary.LittleEndian.PutUint32(late[16:], 777)
	key := (ownerGeneration{}).key("uid")
	if err := inode.put(key, late[:]); err != nil {
		t.Fatal(err)
	}
	check(500, 600)
	if err := inode.setOwners(0, false, 700, true); err != nil {
		t.Fatal(err)
	}
	check(500, 700)
	inode.retireOwnerOverrides()
	if _, err := inode.get(key, late[:]); err != unix.ENODATA {
		t.Fatalf("stale override was retained: %v", err)
	}
	check(500, 700)
	// An unsuccessful publish leaves the entire last pair intact.
	closed := metadataTarget{fd: 1 << 30}
	if err := closed.setOwners(800, true, 900, true); err != unix.EBADF {
		t.Fatalf("closed fd: %v", err)
	}
	check(500, 700)
}

func TestMissingAndInvalidMetadata(t *testing.T) {
	target := metadataTarget{path: t.TempDir(), fd: -1}
	attr := fuse.Attr{Mode: syscall.S_IFDIR | 06755, Owner: fuse.Owner{Uid: 100, Gid: 200}}
	if e := target.apply(&attr); e != 0 || attr.Uid != 100 || attr.Gid != 200 || attr.Mode != syscall.S_IFDIR|0755 {
		t.Fatalf("unexpected host fallback: %+v, %v", attr, e)
	}
	if err := target.put("created", []byte{0}); err != nil {
		t.Fatal(err)
	}
	if e := target.apply(&attr); e != syscall.EIO {
		t.Fatalf("invalid creator record produced %v", e)
	}
	if err := unix.Lremovexattr(target.path, privatePrefix+"created"); err != nil {
		t.Fatal(err)
	}
	if err := target.put("uid", []byte{}); err != nil {
		t.Fatal(err)
	}
	if e := target.apply(&attr); e != syscall.EIO {
		t.Fatalf("truncated uid produced %v", e)
	}
}
