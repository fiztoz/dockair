//go:build darwin

package main

import "golang.org/x/sys/unix"

// Host-only filesystem/protocol tests. The shipped Linux binary uses openat2
// to reject even same-device bind mounts.
func openChild(fd int, name string) (int, error) {
	return unix.Openat(fd, name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
}
