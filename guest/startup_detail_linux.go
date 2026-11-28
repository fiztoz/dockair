//go:build linux && dockair_startup_detail

package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// This read-only port is compiled only into the startup benchmark image. It
// accepts no paths or commands and reports fixed proc counters and init files.
func init() {
	if os.Getpid() == 1 {
		files := make(map[string]map[string]int64)
		for _, path := range []string{"/sbin/vminitd.stock", "/sbin/vmexec"} {
			row, err := fileResidency(path)
			if err != nil {
				fmt.Fprintln(os.Stderr, "startup before stock init:", err)
				return
			}
			files[path] = row
		}
		data, _ := json.Marshal(files)
		fmt.Fprintln(os.Stderr, "DOCKAIR_STARTUP_BEFORE_EXEC", string(data))
	}
	if len(os.Args) == 2 && os.Args[1] == "--dockair-receive" {
		go func() {
			if err := listenStartupDetail(); err != nil {
				fmt.Fprintln(os.Stderr, "startup memory diagnostic:", err)
			}
		}()
	}
}

func procCounters(path, unit string, keys ...string) (map[string]uint64, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	fields := make(map[string]uint64)
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) < 2 || (unit != "" && (len(f) != 3 || f[2] != unit)) {
			continue
		}
		for _, k := range keys {
			if strings.TrimSuffix(f[0], ":") == k {
				n, err := strconv.ParseUint(f[1], 10, 64)
				if err != nil {
					return nil, err
				}
				fields[k] = n
			}
		}
	}
	return fields, nil
}

func fileResidency(path string) (map[string]int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	n := info.Size()
	if n <= 0 || n > 256<<20 {
		return nil, fmt.Errorf("unexpected file size for %s", path)
	}
	// mmap(PROT_NONE) plus mincore queries presence without faulting file data.
	data, err := unix.Mmap(int(f.Fd()), 0, int(n), unix.PROT_NONE, unix.MAP_SHARED)
	if err != nil {
		return nil, err
	}
	defer unix.Munmap(data)
	page := int64(os.Getpagesize())
	vec := make([]byte, (n+page-1)/page)
	_, _, callErr := unix.Syscall(unix.SYS_MINCORE, uintptr(unsafe.Pointer(&data[0])), uintptr(n), uintptr(unsafe.Pointer(&vec[0])))
	if callErr != 0 {
		return nil, callErr
	}
	var resident int64
	for _, v := range vec {
		if v&1 != 0 {
			resident++
		}
	}
	return map[string]int64{"fileBytes": n, "residentPages": resident, "residentBytes": resident * page, "totalPages": int64(len(vec))}, nil
}

func startupSnapshot() ([]byte, error) {
	mem, err := procCounters("/proc/meminfo", "kB", "MemTotal", "MemFree", "MemAvailable", "Buffers", "Cached", "SwapCached", "Active(file)", "Inactive(file)", "AnonPages", "Shmem", "Slab", "SReclaimable", "SUnreclaim", "PageTables", "KernelStack", "Unevictable", "Dirty", "Writeback", "Mapped")
	if err != nil {
		return nil, err
	}
	for _, k := range []string{"MemTotal", "MemAvailable", "Cached", "AnonPages", "Slab"} {
		if _, ok := mem[k]; !ok {
			return nil, fmt.Errorf("missing %s in guest meminfo", k)
		}
	}
	status, err := procCounters("/proc/1/status", "kB", "VmRSS", "RssAnon", "RssFile", "RssShmem")
	if err != nil {
		return nil, err
	}
	vm, err := procCounters("/proc/vmstat", "", "nr_balloon_pages", "oom_kill", "pgscan_direct", "pswpin", "pswpout")
	if err != nil {
		return nil, err
	}
	for _, key := range []string{"nr_balloon_pages", "oom_kill", "pgscan_direct"} {
		if _, ok := vm[key]; !ok {
			return nil, fmt.Errorf("missing %s in guest vmstat", key)
		}
	}
	files := map[string]map[string]int64{}
	for _, path := range []string{"/sbin/vminitd.stock", "/sbin/vmexec"} {
		files[path], err = fileResidency(path)
		if err != nil {
			return nil, err
		}
	}
	return json.Marshal(map[string]any{"meminfoKiB": mem, "pid1StatusKiB": status, "files": files,
		"vmstat": vm, "pageSize": os.Getpagesize(), "guestBalloonKiB": vm["nr_balloon_pages"] * uint64(os.Getpagesize()/1024)})
}

func listenStartupDetail() error {
	var fd int
	var err error
	for i := 0; i < 100; i++ {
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
	if err = unix.Bind(fd, &unix.SockaddrVM{CID: unix.VMADDR_CID_ANY, Port: 4042}); err != nil {
		return err
	}
	if err = unix.Listen(fd, 2); err != nil {
		return err
	}
	for {
		conn, addr, err := unix.Accept4(fd, unix.SOCK_CLOEXEC|unix.SOCK_NONBLOCK)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		if peer, ok := addr.(*unix.SockaddrVM); ok && peer.CID == unix.VMADDR_CID_HOST {
			data, err := startupSnapshot()
			if err != nil {
				data, _ = json.Marshal(map[string]string{"error": err.Error()})
			}
			_, _ = unix.Write(conn, append(data, '\n'))
		}
		unix.Close(conn)
	}
}
