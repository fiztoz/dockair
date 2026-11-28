//go:build linux

package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

const (
	loopControlGetFree = 0x4c82
	loopConfigure      = 0x4c0a
	loopGetStatus64    = 0x4c05
	loopClearFD        = 0x4c01
)

// struct loop_config from Linux's uapi/linux/loop.h.
type loopConfig struct {
	FD, BlockSize uint32
	Info          loopInfo
	Reserved      [8]uint64
}

func ioctl(fd int, op uintptr, arg unsafe.Pointer) (int, error) {
	for {
		n, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), op, uintptr(arg))
		if errno == syscall.EINTR {
			continue
		}
		if errno != 0 {
			return 0, errno
		}
		return int(n), nil
	}
}

func loopStatus(fd int) (loopInfo, error) {
	var info loopInfo
	_, err := ioctl(fd, loopGetStatus64, unsafe.Pointer(&info))
	return info, err
}

// Only the trusted management member gets the guest's block devices. Some
// devtmpfs configurations require a device node to be created on first use.
func openDevice(name string, mode uint32, major, minor uint64, flags int) (int, error) {
	path := "/dev/" + name
	rdev := major<<8 | minor&0xff | (minor&0xfff00)<<12
	flags |= syscall.O_NOFOLLOW | syscall.O_CLOEXEC | syscall.O_NONBLOCK
	fd, err := syscall.Open(path, flags, 0)
	if errors.Is(err, syscall.ENOENT) {
		if err := syscall.Mknod(path, mode|0600, int(rdev)); err != nil && !errors.Is(err, syscall.EEXIST) {
			return -1, err
		}
		fd, err = syscall.Open(path, flags, 0)
	}
	if err != nil {
		return -1, err
	}
	var st syscall.Stat_t
	if err = syscall.Fstat(fd, &st); err != nil || st.Mode&syscall.S_IFMT != mode || st.Rdev != rdev {
		syscall.Close(fd)
		return -1, fmt.Errorf("unexpected device at %s", path)
	}
	return fd, nil
}

func openLoop(slot int, flags int) (int, error) {
	return openDevice("loop"+strconv.Itoa(slot), syscall.S_IFBLK, 7, uint64(slot), flags)
}

func openBacking(token string) (*os.File, backingID, error) {
	id := backingID{token: token}
	dir, err := syscall.Open("/stage", syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, id, err
	}
	defer syscall.Close(dir)
	var parent syscall.Stat_t
	if err := syscall.Fstat(dir, &parent); err != nil {
		return nil, id, err
	}
	if parent.Mode&0077 != 0 {
		return nil, id, errors.New("the staging directory is not private")
	}
	fd, err := syscall.Openat(dir, token+".ext4", syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, id, err
	}
	file := os.NewFile(uintptr(fd), token+".ext4")
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		file.Close()
		return nil, id, err
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFREG || st.Mode&0077 != 0 ||
		st.Nlink != 1 || st.Uid != parent.Uid || st.Dev != parent.Dev {
		file.Close()
		return nil, id, errors.New("expected a private, single-link image owned by the staging directory owner")
	}
	id.dev, id.inode = st.Dev, st.Ino
	return file, id, nil
}

func existingSlot(id backingID) (int, error) {
	blocks, err := os.ReadDir("/sys/block")
	if err != nil {
		return -1, err
	}
	found := -1
	for _, block := range blocks {
		name := block.Name()
		if !strings.HasPrefix(name, "loop") {
			continue
		}
		slot, err := parseSlot(strings.TrimPrefix(name, "loop"))
		if err != nil {
			return -1, err
		}
		fd, err := openLoop(slot, syscall.O_RDONLY)
		if err != nil {
			return -1, err
		}
		info, err := loopStatus(fd)
		syscall.Close(fd)
		if errors.Is(err, syscall.ENXIO) {
			continue // an unbound slot
		}
		if err != nil {
			return -1, err
		}
		match, err := id.matches(info)
		if err != nil {
			return -1, err
		}
		if match {
			if found != -1 || info.Number != uint32(slot) {
				return -1, errors.New("ambiguous loop mapping")
			}
			found = slot
		}
	}
	return found, nil
}

func attach(file *os.File, id backingID) (int, error) {
	// Match an existing mapping before inspecting its contents. The running
	// filesystem may have updated its superblock since the first attachment.
	old, err := existingSlot(id)
	if err != nil || old >= 0 {
		return old, err
	}
	var magic [2]byte
	if _, err := file.ReadAt(magic[:], 1024+56); err != nil || binary.LittleEndian.Uint16(magic[:]) != 0xef53 {
		return -1, errors.New("staged root is not an ext filesystem")
	}
	control, err := openDevice("loop-control", syscall.S_IFCHR, 10, 237, syscall.O_RDWR)
	if err != nil {
		return -1, err
	}
	defer syscall.Close(control)
	slot, err := ioctl(control, loopControlGetFree, nil)
	if err != nil {
		return -1, err
	}
	if slot < 0 || slot > maxSlot {
		return -1, errors.New("kernel returned an invalid loop slot")
	}
	fd, err := openLoop(slot, syscall.O_RDWR)
	if err != nil {
		return -1, err
	}
	defer syscall.Close(fd)
	cfg := loopConfig{FD: uint32(file.Fd())}
	copy(cfg.Info.Name[:], id.tag())
	// Atomically establish both the backing and its ownership tag. A later
	// invocation can recover the slot even if this process dies before printing it.
	if _, err := ioctl(fd, loopConfigure, unsafe.Pointer(&cfg)); err != nil {
		return -1, err
	}
	runtime.KeepAlive(file)
	return slot, nil
}

func detach(file *os.File, id backingID, slot int) error {
	// O_EXCL prevents clearing a filesystem still claimed by a mount.
	fd, err := openLoop(slot, syscall.O_RDWR|syscall.O_EXCL)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)
	info, err := loopStatus(fd)
	if errors.Is(err, syscall.ENXIO) {
		other, err := existingSlot(id)
		if err != nil {
			return err
		}
		if other >= 0 {
			return errors.New("owned backing is attached to a different slot")
		}
		return file.Sync()
	}
	if err != nil {
		return err
	}
	match, err := id.matches(info)
	if err != nil {
		return err
	}
	if !match || info.Number != uint32(slot) {
		return errors.New("refusing to detach an unrelated loop device")
	}
	if err := syscall.Fsync(fd); err != nil {
		return err
	}
	if _, err := ioctl(fd, loopClearFD, nil); err != nil {
		return err
	}
	if _, err := loopStatus(fd); !errors.Is(err, syscall.ENXIO) {
		return errors.New("kernel has not released the backing yet")
	}
	return file.Sync()
}

func run(args []string) error {
	if len(args) == 1 && args[0] == "serve" {
		// PID 1 has no listeners. Each management operation is a fresh OCI
		// exec initiated by the host supervisor.
		stop := make(chan os.Signal, 1)
		signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
		<-stop
		return nil
	}
	if !(len(args) == 2 && args[0] == "attach" || len(args) == 3 && args[0] == "detach") || !validToken(args[1]) {
		return errors.New("expected serve, attach TOKEN, or detach TOKEN SLOT")
	}
	var slot int
	var err error
	if args[0] == "detach" {
		slot, err = parseSlot(args[2])
		if err != nil {
			return err
		}
	}
	// The manager has its own ext4 root. A directory flock serializes all
	// its execs without relying on cross-host lock semantics of VirtioFS.
	root, err := os.Open("/")
	if err != nil {
		return err
	}
	defer root.Close()
	if err := syscall.Flock(int(root.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	file, id, err := openBacking(args[1])
	if err != nil {
		return err
	}
	defer file.Close()
	if args[0] == "detach" {
		return detach(file, id, slot)
	}
	slot, err = attach(file, id)
	if err == nil {
		_, err = fmt.Println(slot)
	}
	return err
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "loop-manager:", err)
		os.Exit(1)
	}
}
