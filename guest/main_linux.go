//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const stock = "/sbin/vminitd.stock"

func main() {
	var err error
	if len(os.Args) == 2 && os.Args[1] == "--dockair-receive" {
		go func() {
			if err := listenMemory(); err != nil {
				fmt.Fprintln(os.Stderr, "dockair guest memory telemetry:", err)
			}
		}()
		err = listen()
	} else if os.Getpid() == 1 {
		// Bind the original binary over the shim before handing over PID 1:
		// stock .cz-init bind mounts and subsequent agent execs then see stock vminitd.
		// The receiver's exec has already completed when StartProcess returns.
		_, err = os.StartProcess("/sbin/vminitd", []string{"dockair-sync", "--dockair-receive"},
			&os.ProcAttr{Files: []*os.File{os.Stdin, os.Stdout, os.Stderr}, Env: os.Environ()})
		if err == nil {
			err = unix.Mount(stock, "/sbin/vminitd", "", unix.MS_BIND, "")
		}
		if err == nil {
			err = unix.Exec("/sbin/vminitd", os.Args, os.Environ())
		}
	} else {
		err = unix.Exec(stock, os.Args, os.Environ())
	}
	fmt.Fprintln(os.Stderr, "dockair guest:", err)
	os.Exit(1)
}

func openChild(fd int, name string) (int, error) {
	return unix.Openat2(fd, name, &unix.OpenHow{
		Flags:   unix.O_RDONLY | unix.O_DIRECTORY | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_XDEV,
	})
}

func workloadRoot(id string) (*os.File, error) {
	// vminitd owns the OCI bundle and spec outside the workload. A bind or a
	// read-only root would either hide the mirror or violate the workload's requested semantics.
	bundle := filepath.Join("/run/container", id)
	specFile, err := os.Open(filepath.Join(bundle, "config.json"))
	if err != nil {
		return nil, err
	}
	defer specFile.Close()
	var spec struct {
		Root   *struct{ Readonly bool }       `json:"root"`
		Mounts []struct{ Destination string } `json:"mounts"`
	}
	if err := json.NewDecoder(io.LimitReader(specFile, 4<<20)).Decode(&spec); err != nil {
		return nil, err
	}
	if spec.Root == nil || spec.Root.Readonly {
		return nil, errors.New("guest sync needs a writable workload rootfs")
	}
	mirrorPath := "/" + mirrorName
	for _, mount := range spec.Mounts {
		dest := filepath.Clean(mount.Destination)
		if dest == "/" || dest == mirrorPath || strings.HasPrefix(dest, mirrorPath+"/") {
			return nil, errors.New("workload mount overlaps the dedicated mirror")
		}
	}
	fd, err := unix.Open(filepath.Join(bundle, "rootfs"), unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	root := os.NewFile(uintptr(fd), "guest-rootfs")
	var fs unix.Statfs_t
	var bundleStat, rootStat unix.Stat_t
	if err := unix.Fstatfs(fd, &fs); err != nil || fs.Type != unix.EXT4_SUPER_MAGIC ||
		unix.Stat(bundle, &bundleStat) != nil || unix.Fstat(fd, &rootStat) != nil || rootStat.Dev == bundleStat.Dev {
		root.Close()
		return nil, errors.New("container rootfs must be a separately mounted guest ext4 filesystem")
	}
	return root, nil
}

func listen() error {
	var fd int
	var err error
	for attempt := 0; attempt < 100; attempt++ {
		fd, err = unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if err := unix.Bind(fd, &unix.SockaddrVM{CID: unix.VMADDR_CID_ANY, Port: 4040}); err != nil {
		return err
	}
	if err := unix.Listen(fd, 4); err != nil {
		return err
	}
	var tree mirror
	occupied := make(chan struct{}, 1)
	for {
		conn, addr, err := unix.Accept4(fd, unix.SOCK_NONBLOCK|unix.SOCK_CLOEXEC)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		peer, ok := addr.(*unix.SockaddrVM)
		if !ok || peer.CID != unix.VMADDR_CID_HOST {
			unix.Close(conn)
			continue
		}
		file := os.NewFile(uintptr(conn), "host-vsock")
		select {
		case occupied <- struct{}{}:
			go func() { defer func() { file.Close(); <-occupied }(); serve(file, &tree, workloadRoot) }()
		default:
			file.Close()
		}
	}
}
