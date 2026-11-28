//go:build linux && (dockair_startup_detail || dockair_init_readahead_16)

package main

import (
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

func setInitDiskReadahead(label string) (result error) {
	var root unix.Stat_t
	var fs unix.Statfs_t
	if err := unix.Stat("/", &root); err != nil {
		return err
	}
	if err := unix.Statfs("/", &fs); err != nil {
		return err
	}
	if fs.Type != unix.EXT4_SUPER_MAGIC {
		return fmt.Errorf("init root must be an ext4 block filesystem")
	}
	if err := unix.Statfs("/sys", &fs); err != nil {
		return err
	}
	if fs.Type != unix.SYSFS_MAGIC {
		if err := unix.Mount("sysfs", "/sys", "sysfs", unix.MS_NOEXEC|unix.MS_NOSUID|unix.MS_NODEV, ""); err != nil {
			return err
		}
		defer func() {
			if err := unix.Unmount("/sys", 0); err != nil && result == nil {
				result = err
			}
		}()
	}
	number := fmt.Sprintf("%d:%d", unix.Major(root.Dev), unix.Minor(root.Dev))
	path := "/sys/dev/block/" + number
	dev, err := os.ReadFile(path + "/dev")
	if err != nil {
		return err
	}
	identity, err := os.ReadFile(path + "/uevent")
	if err != nil {
		return err
	}
	if strings.TrimSpace(string(dev)) != number || !strings.Contains("\n"+string(identity), "\nDEVTYPE=disk\n") {
		return fmt.Errorf("init root %s must be a whole block device with its own queue", number)
	}
	setting := path + "/queue/read_ahead_kb"
	before, err := os.ReadFile(setting)
	if err != nil {
		return err
	}
	// Open only the existing kernel attribute, and only after checking it belongs
	// to the disk backing /. Workload disks and other queues are never enumerated.
	file, err := os.OpenFile(setting, os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	_, writeErr := file.WriteString("16\n")
	closeErr := file.Close()
	if writeErr != nil {
		return writeErr
	}
	if closeErr != nil {
		return closeErr
	}
	after, err := os.ReadFile(setting)
	if err != nil {
		return err
	}
	if strings.TrimSpace(string(after)) != "16" {
		return fmt.Errorf("read_ahead_kb readback %q", after)
	}
	fmt.Fprintf(os.Stderr, "%s init-disk %s read-ahead %s -> 16 KiB verified\n",
		label, number, strings.TrimSpace(string(before)))
	return nil
}
