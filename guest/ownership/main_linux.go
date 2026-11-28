// dockair-bindfs serves the contents of one existing VirtioFS directory. The caller
// runs it in the guest init namespace before starting the workload.
package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"
)

func serve(source, mountpoint string, readOnly bool) error {
	if !filepath.IsAbs(source) || !filepath.IsAbs(mountpoint) || source == mountpoint {
		return fmt.Errorf("expected different absolute source and mount paths")
	}
	var sourceStat unix.Statfs_t
	if err := unix.Statfs(source, &sourceStat); err != nil {
		return err
	}
	if sourceStat.Type != unix.FUSE_SUPER_MAGIC {
		return fmt.Errorf("source is not a VirtioFS share")
	}
	sourceDir, err := unix.Open(source, unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(sourceDir)

	fd, err := unix.Open("/dev/fuse", unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	flags := uintptr(unix.MS_NOSUID | unix.MS_NODEV)
	if readOnly {
		flags |= unix.MS_RDONLY
	}
	opts := fmt.Sprintf("fd=%d,rootmode=40000,user_id=0,group_id=0,allow_other,default_permissions", fd)
	if err := unix.Mount("dockair-bindfs", mountpoint, "fuse.dockair-bindfs", flags, opts); err != nil {
		return err
	}
	// A backing tree can be renamed or have its symlinks replaced by the Mac or
	// another VM at any time. Confine all subsequent path traversal to this
	// export, including the upstream loopback implementation's path operations.
	if err := unix.Fchdir(sourceDir); err != nil {
		return err
	}
	if err := unix.Chroot("."); err != nil {
		return err
	}
	if err := unix.Chdir("/"); err != nil {
		return err
	}
	var st syscall.Stat_t
	if err := syscall.Stat("/", &st); err != nil {
		return err
	}
	data := &fs.LoopbackRoot{Path: "/", Dev: uint64(st.Dev)}
	data.NewNode = func(r *fs.LoopbackRoot, _ *fs.Inode, _ string, _ *syscall.Stat_t) fs.InodeEmbedder {
		return &node{LoopbackNode: fs.LoopbackNode{RootData: r}}
	}
	root := &node{LoopbackNode: fs.LoopbackNode{RootData: data}}
	data.RootNode = root
	zero := time.Duration(0)
	options := &fs.Options{
		NullPermissions: true,
		RootStableAttr:  &fs.StableAttr{Ino: st.Ino, Gen: 1},
		AttrTimeout:     &zero, EntryTimeout: &zero, NegativeTimeout: &zero,
		MountOptions: fuse.MountOptions{
			Name: "dockair-bindfs", FsName: "dockair-bindfs",
			DisableReadDirPlus: true,
			DisableSplice:      true, // The confined daemon has no guest /dev/null for go-fuse's splice pool.
		},
	}
	server, err := fuse.NewServer(fs.NewNodeFS(root, options), fmt.Sprintf("/dev/fd/%d", fd), &options.MountOptions)
	if err != nil {
		return err
	}
	server.Serve()
	return nil
}

func main() {
	readOnly := flag.Bool("read-only", false, "serve this directory read-only")
	flag.Parse()
	if flag.NArg() != 2 {
		fmt.Fprintln(os.Stderr, "usage: dockair-bindfs [--read-only] SOURCE MOUNTPOINT")
		os.Exit(2)
	}
	if err := serve(flag.Arg(0), flag.Arg(1), *readOnly); err != nil {
		fmt.Fprintln(os.Stderr, "dockair-bindfs:", err)
		os.Exit(1)
	}
}
